//! Running pure-Rust work with the GVL released.
//!
//! Inflating a chunk or deflating one takes real CPU time; letting other
//! Ruby threads run meanwhile is the point of a native core. Only work that
//! touches no Ruby object may run this way, which here means anything over a
//! `Source::File`, `Source::Memory` or the writer's file and memory sinks,
//! never a `Source::Ruby` or `Sink::Ruby` (their reads and writes call
//! back into the interpreter).
//!
//! The work can be interrupted. Ruby asks a thread without the GVL to stop
//! (`Thread#kill`, `Thread#raise`, `Timeout`, Ctrl-C) by calling an
//! "unblock function" from another thread; ours sets the call's
//! cancellation flag, the long loops (`check`, `Cancellable`) see it within
//! a chunk and return a `Cancelled` error, and once the GVL is back
//! `errors::io_error` raises the interrupt Ruby has pending.

use std::cell::RefCell;
use std::ffi::c_void;
use std::fmt;
use std::io::{self, Read};
use std::panic::{catch_unwind, resume_unwind, AssertUnwindSafe};
use std::ptr::null_mut;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::Result as ThreadResult;

/// The cancellation flag of the call this OS thread is running without
/// the GVL, if any. Worker threads a call spawns are handed it with
/// `with_token`.
pub type Token = Option<Arc<AtomicBool>>;

// The initializers are already `const`; the lint misreads the macro.
#[allow(clippy::missing_const_for_thread_local)]
mod slots {
    use super::{RefCell, Token};
    thread_local! {
        pub(super) static TOKEN: RefCell<Token> = const { RefCell::new(None) };
        /// An exception that asking about interrupts raised, for
        /// `errors::interrupted` to raise in its place. It is in no queue
        /// of Ruby's and on no stack meanwhile, so it is held rooted: the
        /// GC would otherwise free it, and raising it later crashed.
        pub(super) static RAISED: RefCell<Option<crate::source::RubyError>> = const { RefCell::new(None) };
    }
}
use slots::{RAISED, TOKEN};

/// How often Ruby may decline to release the GVL (see `without_gvl`)
/// before the work is run with it held.
const MAX_REFUSALS: u32 = 3;

/// The error a loop returns when its call has been asked to stop.
#[derive(Debug)]
pub struct Cancelled;

impl fmt::Display for Cancelled {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("interrupted")
    }
}

impl std::error::Error for Cancelled {}

/// The error of a call given up before any of it ran, an exception
/// having been waiting for the thread: whatever it works on is as it was.
#[derive(Debug)]
pub struct Unstarted;

impl fmt::Display for Unstarted {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("interrupted")
    }
}

impl std::error::Error for Unstarted {}

/// This thread's cancellation flag, to hand to threads it spawns.
pub fn token() -> Token {
    TOKEN.with(|t| t.borrow().clone())
}

/// Runs `f` with `token` as this thread's cancellation flag.
pub fn with_token<R>(token: Token, f: impl FnOnce() -> R) -> R {
    struct Restore(Token);
    impl Drop for Restore {
        fn drop(&mut self) {
            let previous = self.0.take();
            TOKEN.with(|t| *t.borrow_mut() = previous);
        }
    }
    let _restore = Restore(TOKEN.with(|t| t.replace(token)));
    f()
}

/// Whether the call this thread is running has been asked to stop.
pub fn cancelled() -> bool {
    TOKEN.with(|t| {
        t.borrow()
            .as_ref()
            .is_some_and(|flag| flag.load(Ordering::Acquire))
    })
}

/// `Err(Cancelled)` once the call has been asked to stop: for loops to
/// call between chunks.
pub fn check() -> io::Result<()> {
    if cancelled() {
        Err(io::Error::other(Cancelled))
    } else {
        Ok(())
    }
}

/// Whether `err` is a loop giving up because its call was asked to stop.
pub fn is_cancelled(err: &io::Error) -> bool {
    err.get_ref()
        .is_some_and(|e| e.is::<Cancelled>() || e.is::<Unstarted>())
}

/// Whether `err` is a call given up before it ran at all.
pub fn is_unstarted(err: &io::Error) -> bool {
    err.get_ref().is_some_and(|e| e.is::<Unstarted>())
}

/// A reader that stops with `Cancelled` once its call has been asked to.
pub struct Cancellable<R>(pub R);

impl<R: Read> Read for Cancellable<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        check()?;
        self.0.read(buf)
    }
}

struct Call<F, R> {
    f: Option<F>,
    token: Token,
    out: Option<ThreadResult<R>>,
}

unsafe extern "C" fn trampoline<F: FnOnce() -> R, R>(data: *mut c_void) -> *mut c_void {
    // SAFETY: `data` is the `Call` that `without_gvl` built on its stack and
    // outlives this call.
    let call = unsafe { &mut *(data as *mut Call<F, R>) };
    let f = call.f.take().expect("trampoline runs once");
    let token = call.token.clone();
    // A panic must not unwind through the C frame of the Ruby VM.
    call.out = Some(catch_unwind(AssertUnwindSafe(|| with_token(token, f))));
    null_mut()
}

/// The trampoline for `call`'s closure, whose type cannot be named.
fn trampoline_for<F: FnOnce() -> R, R>(
    _call: &Call<F, R>,
) -> unsafe extern "C" fn(*mut c_void) -> *mut c_void {
    trampoline::<F, R>
}

/// Called by Ruby, from whichever thread delivers the interrupt and
/// possibly without the GVL: it only raises the flag.
unsafe extern "C" fn unblock(data: *mut c_void) {
    // SAFETY: `data` points at the flag `without_gvl` keeps alive (in an
    // Arc it holds) for the whole blocking call.
    let flag = unsafe { &*(data as *const AtomicBool) };
    flag.store(true, Ordering::Release);
}

/// What a call returns when it is given up before it began, because an
/// exception is waiting for the thread: an error that `errors` turns
/// into that exception (`Unstarted` inside it).
pub trait Interrupt {
    fn interrupted() -> Self;
}

/// The io error of a call that did not run.
pub fn unstarted() -> io::Error {
    io::Error::other(Unstarted)
}

impl<T> Interrupt for io::Result<T> {
    fn interrupted() -> Self {
        Err(unstarted())
    }
}

impl<T> Interrupt for zip::result::ZipResult<T> {
    fn interrupted() -> Self {
        Err(zip::result::ZipError::Io(unstarted()))
    }
}

/// Runs `f` with the GVL released and returns its result. `f` must not
/// touch the Ruby heap (no `Value`, no `RString` slice, no `Ruby` handle).
/// A panic inside `f` is re-raised on this side of the FFI boundary. If
/// Ruby interrupts the thread meanwhile, `cancelled()` turns true inside
/// `f`, whose loops should then wind up with `Cancelled`.
///
/// With an exception already waiting for the thread, `f` is not run at
/// all: not every `f` has a loop that would notice, and one that ran to
/// its end used to leave the exception unraised.
pub fn without_gvl<F: FnOnce() -> R, R: Interrupt>(f: F) -> R {
    if exception_held() {
        return R::interrupted();
    }
    released(f).unwrap_or_else(|_| R::interrupted())
}

/// `without_gvl` for work that must be done whatever is waiting: putting
/// an archive back, closing one. An exception met on the way stays held
/// for `raise_pending`, or for the next call to give up for.
pub fn without_gvl_regardless<F: FnOnce() -> R, R>(f: F) -> R {
    match released(f) {
        Ok(r) => r,
        // Here, with the GVL held and nothing to cancel it.
        Err(f) => with_token(None, f),
    }
}

/// Whether an exception taken off Ruby's queue is still waiting here.
fn exception_held() -> bool {
    RAISED.with(|r| r.borrow().is_some())
}

/// Releases the GVL for `f`. `Err(f)` when an exception is waiting for
/// the thread, with `f` not run.
fn released<F: FnOnce() -> R, R>(f: F) -> Result<R, F> {
    let flag = Arc::new(AtomicBool::new(false));
    let token = Some(Arc::clone(&flag));
    let mut call = Call {
        f: Some(f),
        token,
        out: None,
    };
    // The `2` variant matters: plain `rb_thread_call_without_gvl` checks for pending interrupts on
    // the way out and raises them with a longjmp straight through these
    // Rust frames, skipping their destructors (a `RefCell` borrow left
    // held, a buffer leaked). This one leaves that to the caller, and the
    // `Cancelled` error our loops return gets the interrupt raised the
    // safe way (`errors::interrupted`), or Ruby raises it at its next
    // check once we are back in Ruby code.
    let mut refusals = 0;
    loop {
        // SAFETY: `call` and `flag` outlive the blocking call, and the
        // unblock function only stores to the flag.
        unsafe {
            rb_sys::rb_thread_call_without_gvl2(
                Some(trampoline_for(&call)),
                &mut call as *mut _ as *mut c_void,
                Some(unblock),
                Arc::as_ptr(&flag) as *mut c_void,
            );
        }
        let Some(run) = call.f.take() else { break };
        // Ruby returned without running `f`: an interrupt flag was set.
        // Often that is only its routine thread-scheduling timer; running
        // `f` with the GVL held then would make it impossible to
        // interrupt and keep every other thread waiting. So: with an
        // exception queued for this thread (`Thread#raise`, `Timeout`,
        // Ctrl-C), `f` is handed back unrun, and the exception is raised
        // the usual way (`errors::interrupted`). Otherwise Ruby handles
        // what is pending and the GVL is released on another try.
        if exception_pending() {
            return Err(run);
        }
        refusals += 1;
        if refusals > MAX_REFUSALS {
            // Refused again and again: run it here, as it always could.
            return Ok(with_token(call.token.take(), run));
        }
        if !handle_routine_interrupts() {
            return Err(run);
        }
        call.f = Some(run);
    }
    match call.out.take().expect("trampoline ran") {
        Ok(r) => Ok(r),
        Err(panic) => resume_unwind(panic),
    }
}

/// Whether an exception is queued for this thread, waiting for its next
/// interrupt check: `Thread#pending_interrupt?`, which leaves it queued.
///
/// Calling a method is itself an interrupt check, so the exception can be
/// raised by this very call. It is then no longer queued anywhere: it is
/// kept for `errors::interrupted` to raise, and this says it is pending.
/// Dropping it, as this once did, lost the exception for good: a
/// `Timeout` that fired at that moment never fired again, and the work it
/// guarded ran on.
fn exception_pending() -> bool {
    use magnus::prelude::*;
    let Ok(ruby) = magnus::Ruby::get() else {
        return false;
    };
    match ruby
        .thread_current()
        .funcall::<_, _, bool>("pending_interrupt?", ())
    {
        Ok(pending) => pending,
        Err(raised) => {
            hold(raised);
            true
        }
    }
}

/// Lets Ruby handle the interrupts it has pending for this thread, none of
/// them an exception queued for it (`exception_pending` said so): thread
/// scheduling, finalizers, signal traps. False if one of those raised
/// after all (a trap handler, say); that exception is kept for
/// `errors::interrupted` to raise.
fn handle_routine_interrupts() -> bool {
    let Ok(ruby) = magnus::Ruby::get() else {
        return false;
    };
    match check_ints(&ruby) {
        Ok(()) => true,
        Err(e) => {
            hold(e);
            false
        }
    }
}

/// Has Ruby handle this thread's pending interrupts now. An exception
/// among them comes back as the error instead of being raised.
pub fn check_ints(ruby: &magnus::Ruby) -> Result<(), magnus::Error> {
    use magnus::rb_sys::AsRawValue;
    let nil = ruby.qnil().as_raw();
    magnus::rb_sys::protect(|| {
        // SAFETY: the GVL is held, and `protect` turns what this raises
        // into an `Err` rather than a longjmp through Rust frames.
        unsafe { rb_sys::rb_thread_check_ints() };
        nil
    })
    .map(|_| ())
}

/// Keeps an exception that came off Ruby's queue, rooted, until it is
/// raised. One already held stays: it came first.
fn hold(raised: magnus::Error) {
    RAISED.with(|r| {
        let mut slot = r.borrow_mut();
        if slot.is_none() {
            *slot = Some(crate::source::RubyError::new(raised));
        }
    });
}

/// The exception held, if any; taken.
pub fn take_raised() -> Option<magnus::Error> {
    RAISED
        .with(|r| r.borrow_mut().take())
        .map(crate::source::RubyError::into_error)
}

/// The exception held, as the error to return: for after work that had
/// to be done regardless (`without_gvl_regardless`).
pub fn raise_pending() -> Result<(), magnus::Error> {
    take_raised().map_or(Ok(()), Err)
}

/// `without_gvl` unless the work needs the interpreter (a Ruby-backed
/// source), in which case `f` simply runs inline.
pub fn maybe_without_gvl<F: FnOnce() -> R, R: Interrupt>(needs_gvl: bool, f: F) -> R {
    if needs_gvl {
        f()
    } else {
        without_gvl(f)
    }
}

/// `without_gvl_regardless`, or inline for work that needs the
/// interpreter.
pub fn maybe_without_gvl_regardless<F: FnOnce() -> R, R>(needs_gvl: bool, f: F) -> R {
    if needs_gvl {
        f()
    } else {
        without_gvl_regardless(f)
    }
}
