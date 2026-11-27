#!/usr/bin/env ruby
# split_swift_file.rb — split a god Swift file at its `// MARK: -` boundaries
# into one file per section, and register the new files in the Xcode project.
#
#   ruby scripts/refactor/split_swift_file.rb App/Providers/ProviderClient.swift [--dry-run]
#
# What it does:
#   * every `// MARK: - <Title>` starts a new file <OutDir>/<Title>.swift
#     (the import header is prepended to each file)
#   * refuses to split a section whose #if/#endif are unbalanced
#   * promotes a top-level `private`/`fileprivate` decl to internal when another
#     section references its name (file-scoped privacy cannot survive a split)
#   * refuses to promote a name that another module file already declares
#     non-privately
#   * updates project.pbxproj: removes the old file reference, adds the new
#     files to every target that compiled the old one
#
# Verify afterwards with:
#   scripts/agent/gate.sh --resource build -- \
#     xcodebuild -project LLMUsageCounter.xcodeproj -scheme LLMUsageCounter build
#   scripts/run_tests.sh all

require 'fileutils'
require 'xcodeproj'

REPO_ROOT = File.expand_path('../..', __dir__)
PROJECT_PATH = File.join(REPO_ROOT, 'LLMUsageCounter.xcodeproj')

DRY_RUN = ARGV.delete('--dry-run')
rel = ARGV[0]
abort "usage: ruby scripts/refactor/split_swift_file.rb <repo-relative.swift> [--dry-run]" unless rel
abs = File.expand_path(rel, REPO_ROOT)
abort "not a file: #{abs}" unless File.file?(abs)

lines = File.readlines(abs, chomp: true)
base = File.basename(abs, '.swift')
outdir = File.join(File.dirname(abs), base)

# ── 1. Split at MARK boundaries ─────────────────────────────────────────────
mark_re = /^\/\/ MARK: - (.+)$/
marks = lines.each_index.select { |i| lines[i] =~ mark_re }
abort "no '// MARK: -' sections found in #{rel}" if marks.empty?

header = lines[0...marks.first]
header.each do |l|
  next if l =~ /^\s*(import\s|#if|#endif|#else|\/\/|$)/
  abort "header before the first MARK contains more than imports/comments:\n  #{l}"
end

chunks = marks.each_with_index.map do |mi, k|
  mend = (marks[k + 1] || lines.length) - 1
  { title: lines[mi][mark_re, 1], lines: lines[mi..mend] }
end

# ── 2. Refuse unbalanced #if sections ────────────────────────────────────────
chunks.each do |c|
  ifs = c[:lines].count { |l| l =~ /^#if/ }
  endifs = c[:lines].count { |l| l =~ /^#endif/ }
  abort "section '#{c[:title]}' has #{ifs} #if vs #{endifs} #endif — split manually" if ifs != endifs
end

# ── 3. File names ────────────────────────────────────────────────────────────
def section_file_name(title)
  parts = title.gsub(/[^A-Za-z0-9 ]/, ' ').split
  parts.map { |p| p =~ /\A[A-Z0-9]+\z/ ? p : p.capitalize }.join + '.swift'
end

used = {}
chunks.each do |c|
  name = section_file_name(c[:title])
  if used[name]
    used[name] += 1
    name = "#{name.sub(/\.swift\z/, '')}#{used[name]}.swift"
  else
    used[name] = 1
  end
  c[:file] = name
end

# ── 4. Promote cross-section private decls to internal ───────────────────────
# top-level private/fileprivate decl, allowing modifiers between the access
# level and the keyword (`private final class`, `private nonisolated func`, …);
# `extension` is excluded — promoting an extension changes scope module-wide
decl_re = /^(?<access>private|fileprivate)(?<set>\(set\))?\s+(?:(?:final|nonisolated|unsafe|weak|override|mutating|static|class)\s+)*(?<kind>func|enum|struct|class|actor|typealias|protocol|let|var)\s+(?<name>[A-Za-z_]\w*)/
declared = Hash.new { |h, k| h[k] = [] } # name -> [[chunk idx, line idx, modifier]]
chunks.each_with_index do |c, ci|
  c[:lines].each_with_index do |l, li|
    if (m = l.match(decl_re))
      declared[m[:name]] << [ci, li, m[:access] + m[:set].to_s]
    end
  end
end

promotions = []
declared.each do |name, sites|
  next if sites.length > 1 # already impossible in one valid file, but be safe
  ci, li, mod = sites.first
  referenced_elsewhere = chunks.each_with_index.any? do |other, oi|
    next false if oi == ci
    other[:lines].any? { |l| l =~ /\b#{Regexp.escape(name)}\b/ }
  end
  next unless referenced_elsewhere
  # refuse to promote if another module file declares the name non-privately
  Dir.glob(File.join(REPO_ROOT, '{App,Shared,Widget,CodexUsageKit/Sources}/**/*.swift')).each do |other|
    next if other == abs || other.start_with?(outdir + '/')
    File.readlines(other, chomp: true).each do |l|
      next if l =~ /^\s*(private|fileprivate|\/\/)/
      if l =~ /^(public |internal |nonisolated )?(func|enum|struct|class|actor|typealias|protocol|let|var)\s+#{Regexp.escape(name)}\b/
        abort "cannot promote '#{name}': #{other.sub(REPO_ROOT + '/', '')} declares it non-privately"
      end
    end
  end
  promotions << [ci, li, mod, name]
end

promotions.each do |ci, li, mod, _name|
  chunks[ci][:lines][li] = chunks[ci][:lines][li].sub(/^#{Regexp.escape(mod)}\s*/, '')
end
# `private extension` members stay file-scoped; if the build later reports one
# referenced across files, move that member into a shared support file instead.

# ── 5. Report / write ────────────────────────────────────────────────────────
puts "splitting #{rel} (#{lines.length} lines) into #{chunks.length} files under #{outdir.sub(REPO_ROOT + '/', '')}/"
chunks.each do |c|
  puts "  #{c[:file].ljust(56)} #{c[:lines].length} lines"
end
promotions.each { |_, _, _, name| puts "  promoted to internal: #{name}" }

if DRY_RUN
  puts 'dry run — nothing written'
  exit 0
end

FileUtils.mkdir_p(outdir)
chunks.each do |c|
  File.write(File.join(outdir, c[:file]), (header + c[:lines]).join("\n") + "\n")
end

# ── 6. Update the Xcode project ──────────────────────────────────────────────
proj = Xcodeproj::Project.open(PROJECT_PATH)
old_refs = proj.files.select { |f| f.real_path.to_s == abs }
abort "no project reference found for #{rel}" if old_refs.empty?

old_refs.each do |ref|
  parent = ref.parent
  targets = proj.targets.select do |t|
    t.source_build_phase.files.any? { |bf| bf.file_ref == ref }
  end
  targets.each { |t| t.source_build_phase.remove_file_reference(ref) }
  ref.remove_from_project

  group = parent[base] || parent.new_group(base, base)
  chunks.each do |c|
    new_rel = File.join(File.dirname(rel), base, c[:file])
    new_abs = File.join(REPO_ROOT, new_rel)
    nref = group.new_file(new_rel)
    nref.source_tree = 'SOURCE_ROOT'
    targets.each { |t| t.source_build_phase.add_file_reference(nref) }
    puts "  pbxproj: + #{new_rel} (#{targets.map(&:name).join(', ')})"
  end
end
proj.save
File.delete(abs)
puts "done — removed #{rel}"
