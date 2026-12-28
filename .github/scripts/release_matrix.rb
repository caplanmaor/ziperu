# frozen_string_literal: true

# The release matrix is a committed snapshot, .github/release-matrix.json:
# the platforms a release builds a native gem for, and the Rubies each
# holds an extension for. release.yml builds exactly that, so a release
# never gains or loses a Ruby or a platform because upstream's list moved
# on the day of the tag; it changes when the snapshot is changed, in a
# commit someone reviewed.
#
# This script compares the snapshot with what oxidize-rb's fetch-ci-data
# offers today (its JSON in the CI_DATA environment variable):
#
#   ruby .github/scripts/release_matrix.rb           # exit 1 and a diff when they differ
#   ruby .github/scripts/release_matrix.rb --write   # rewrite the snapshot

require "json"
require "net/http"

SNAPSHOT = File.expand_path("../release-matrix.json", __dir__)
# The gemspec promises 3.1 and up; fetch-ci-data's stable set leaves out the
# minors that are end-of-life (3.1, 3.2) or get security fixes only (3.3),
# so they are added here.
OLDER_RUBIES = %w[3.1 3.2 3.3].freeze
# Rubies that are out but that the cross-build images cannot build for yet,
# with the rb_sys release (whose version is the images' tag) that was found
# lacking. A hold lasts until a newer rb_sys is released; then the Ruby is
# reported as drift again, to be adopted or held anew.
#
# 4.1: the 0.9.130 images stop at 4.0. The unreleased ones hold
# 4.1.0-preview1, of another ABI (oxidize-rb/rb-sys issue 819), and the
# extensions they build for macOS abort on the first call (issue 820).
HELD_RUBIES = { "4.1" => "0.9.130" }.freeze

def latest_rb_sys
  body = Net::HTTP.get(URI("https://rubygems.org/api/v1/versions/rb_sys/latest.json"))
  Gem::Version.new(JSON.parse(body).fetch("version"))
end

data = JSON.parse(ENV.fetch("CI_DATA"))
offered = data.fetch("stable-ruby-versions")
waiting = HELD_RUBIES.slice(*offered)
unless waiting.empty?
  latest = latest_rb_sys
  waiting = waiting.select { |_, lacking| latest <= Gem::Version.new(lacking) }
end
waiting.each { |ruby, lacking| puts "Ruby #{ruby} is held: the rb_sys #{lacking} images cannot build for it" }

live = {
  "platforms" => data.fetch("supported-ruby-platforms").sort,
  "rubies"    => ((OLDER_RUBIES | offered) - waiting.keys).sort_by { |v| v.split(".").map(&:to_i) }
}

if ARGV.include?("--write")
  File.write(SNAPSHOT, "#{JSON.pretty_generate(live)}\n")
  puts "wrote #{SNAPSHOT}"
  exit
end

snapshot = JSON.parse(File.read(SNAPSHOT))
drift = live.keys.flat_map do |key|
  (live[key] - snapshot[key]).map { |v| "  + #{key}: #{v} is available and not in the snapshot" } +
    (snapshot[key] - live[key]).map { |v| "  - #{key}: #{v} is in the snapshot and no longer offered" }
end

if drift.empty?
  puts "release matrix is current: #{snapshot['platforms'].size} platforms, Ruby #{snapshot['rubies'].join(', ')}"
else
  puts "The release matrix has drifted from .github/release-matrix.json:", drift
  puts "Releases keep building the snapshot. To adopt the change, run this script with --write and commit."
  exit 1
end
