#!/usr/bin/env ruby
# frozen_string_literal: true

# add_swift_file.rb <new_file_relative_path> --sibling <existing_file_relative_path>
#
# Adds a brand-new Swift file to project.pbxproj in the same group and the same
# targets as an existing sibling file. Used after hand-creating support files.
#
#   ruby scripts/refactor/add_swift_file.rb \
#     App/Providers/ProviderClient/GrokProvider/GrokTextUtilities.swift \
#     --sibling App/Providers/ProviderClient/GrokProvider/GrokUsageSnapshot.swift

require 'xcodeproj'

REPO_ROOT = File.expand_path('../..', __dir__)
PROJECT_PATH = File.join(REPO_ROOT, 'LLMUsageCounter.xcodeproj')

new_rel = ARGV[0]
sib_idx = ARGV.index('--sibling')
abort 'usage: add_swift_file.rb <new_rel> --sibling <existing_rel>' unless new_rel && sib_idx
sib_rel = ARGV[sib_idx + 1]
abort "file not found: #{new_rel}" unless File.exist?(File.join(REPO_ROOT, new_rel))

proj = Xcodeproj::Project.open(PROJECT_PATH)
sib_refs = proj.files.select { |f| f.real_path.to_s == File.join(REPO_ROOT, sib_rel) }
abort "no project reference found for sibling #{sib_rel}" if sib_refs.empty?

sib_refs.each do |sib|
  parent = sib.parent
  targets = proj.targets.select do |t|
    t.source_build_phase.files.any? { |bf| bf.file_ref == sib }
  end
  base = File.basename(new_rel, '.swift')
  group = parent[base] || parent.new_group(base, base)
  nref = group.new_file(new_rel)
  nref.source_tree = 'SOURCE_ROOT'
  targets.each { |t| t.source_build_phase.add_file_reference(nref) }
  puts "pbxproj: + #{new_rel} (#{targets.map(&:name).join(', ')})"
end
proj.save
