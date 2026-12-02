#!/usr/bin/env ruby
# split_swift_file.rb — split a god Swift file at its `// MARK: -` boundaries
# into one file per section, and register the new files in the Xcode project.
#
#   ruby scripts/refactor/split_swift_file.rb App/Providers/ProviderClient.swift [--dry-run]
#   ruby scripts/refactor/split_swift_file.rb App/SyncCoordinator.swift --by-decls [--max-lines N] [--dry-run]
#
# --by-decls splits at top-level declaration boundaries (for files without
# MARK sections), packing declarations into chunks of at most --max-lines
# (default 800). Each output file is named after the first declaration in it.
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
BY_DECLS = ARGV.delete('--by-decls')
MAX_LINES = (ARGV.delete('--max-lines') ? ARGV.shift : 800).to_i
rel = ARGV[0]
abort "usage: ruby scripts/refactor/split_swift_file.rb <repo-relative.swift> [--by-decls] [--max-lines N] [--dry-run]" unless rel
abs = File.expand_path(rel, REPO_ROOT)
abort "not a file: #{abs}" unless File.file?(abs)

lines = File.readlines(abs, chomp: true)
base = File.basename(abs, '.swift')
outdir = File.join(File.dirname(abs), base)

def unbalanced?(ls)
  ls.count { |l| l =~ /^#if/ } != ls.count { |l| l =~ /^#endif/ }
end

# MARK mode: split at `// MARK: -` boundaries; the leading import/comment run
# is prepended to every output file, and any other pre-MARK content becomes a
# `<Base>Support.swift` chunk. Returns [imports, chunks].
def split_by_marks(lines, base)
  mark_re = /^\/\/ MARK: - (.+)$/
  marks = lines.each_index.select { |i| lines[i] =~ mark_re }
  abort "no '// MARK: -' sections found" if marks.empty?
  header = lines[0...marks.first]
  imports = []
  preamble = []
  header.each do |l|
    if preamble.empty? && l =~ /^\s*(import\s|#if|#endif|#elseif|#else|\/\/|$)/
      imports << l
    else
      preamble << l
    end
  end
  chunks = []
  if preamble.any? { |l| l =~ /\S/ && l !~ /^\s*(\/\/|$)/ }
    chunks << { title: 'Support', file: "#{base}Support.swift",
                 lines: ['// MARK: - Support'] + preamble }
  end
  marks.each_with_index do |mi, k|
    mend = (marks[k + 1] || lines.length) - 1
    chunks << { title: lines[mi][mark_re, 1], lines: lines[mi..mend] }
  end
  [imports, chunks]
end

# --by-decls mode: split at top-level declaration boundaries and pack the
# declarations into chunks of at most max_lines. Each chunk is named after its
# first declaration. Returns [imports, chunks].
def split_by_decls(lines, base, max_lines)
  boundary_re = /^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|nonisolated|final|open)\s+)*(?:struct|enum|class|actor|protocol|extension|func|typealias|let|var)\b/

  # whole-file `#if … #endif` wrapper (e.g. everything inside #if os(macOS)):
  # peel it off and re-wrap every output chunk individually
  wrapper = nil
  first_if = lines.index { |l| l =~ /^#if\b/ }
  first_decl = lines.index { |l| l =~ boundary_re }
  last_code = lines.rindex { |l| !l.strip.empty? && !l.lstrip.start_with?('//') }
  if first_if && first_decl && first_if < first_decl && last_code
    depth = 0
    single_branch = true
    closing = (first_if..last_code).find do |i|
      line = lines[i].strip
      depth += 1 if line.match?(/^#if\b/)
      single_branch = false if depth == 1 && line.match?(/^#(?:else|elseif)\b/)
      depth -= 1 if line.match?(/^#endif\b/)
      depth.zero?
    end
    if single_branch && closing == last_code
      wrapper = [lines[first_if], lines[closing]]
      lines = lines[0...first_if] + lines[(first_if + 1)...closing] + lines[(closing + 1)..-1]
    end
  end

  i = 0
  imports = []
  while i < lines.length && lines[i] =~ /^\s*(import\s|#if|#endif|#elseif|#else|\/\/|$)/
    imports << lines[i]
    i += 1
  end
  rest = lines[i..-1] || []

  units = []
  cur = []
  pending = []
  depth = 0 # brace depth: a boundary only counts at top level (depth 0), so a
            # column-0 `#if` inside a declaration body never splits it
  rest.each do |l|
    code = l.gsub(/"[^"]*"/, '""') # ignore braces inside string literals
    if depth == 0 && (l =~ /^\s*(\/\/|\/\*|\*)/ || l.strip.empty? || l =~ /^\s*@\w+/)
      # comments, blanks and standalone attribute lines wait for their decl
      pending << l
    elsif depth == 0 && (l =~ boundary_re || l =~ /^#if/)
      units << cur unless cur.empty?
      cur = pending + [l]
      pending = []
    else
      cur.concat(pending)
      pending = []
      cur << l
    end
    depth += code.scan('{').count - code.scan('}').count
  end
  units << cur unless cur.empty?

  # keep #if/#endif pairs together: merge while the last unit is unbalanced
  merged = []
  units.each do |u|
    if !merged.empty? && unbalanced?(merged.last)
      merged.last.concat(u)
    else
      merged << u
    end
  end

  chunks = []
  cur = []
  merged.each do |u|
    if !cur.empty? && cur.length + u.length > max_lines
      chunks << cur
      cur = []
    end
    cur.concat(u)
  end
  chunks << cur unless cur.empty?

  name_re = /(?:struct|enum|class|actor|protocol|extension|func|typealias)\s+([A-Za-z_]\w*)/
  chunks = chunks.map do |c|
    first = c.find { |l| l =~ boundary_re }
    decl = first && first[name_re, 1]
    body = decl ? ["// MARK: - #{decl}"] + c : c
    body = [wrapper[0]] + body + [wrapper[1]] if wrapper
    { title: decl || 'Part', lines: body }
  end
  if wrapper
    # Imports before the outer guard (e.g. SwiftUI) remain available everywhere.
    unconditional = lines[0...first_if]
    imports = unconditional + [wrapper[0]] + imports.drop(unconditional.length) + [wrapper[1]]
  end
  [imports, chunks]
end

imports, chunks = BY_DECLS ? split_by_decls(lines, base, MAX_LINES) : split_by_marks(lines, base)

# ── 2. Refuse unbalanced #if sections ────────────────────────────────────────
chunks.each do |c|
  ifs = c[:lines].count { |l| l =~ /^#if/ }
  endifs = c[:lines].count { |l| l =~ /^#endif/ }
  abort "section '#{c[:title]}' has #{ifs} #if vs #{endifs} #endif — split manually" if ifs != endifs
end

# ── 3. File names ────────────────────────────────────────────────────────────
def section_file_name(title)
  parts = title.gsub(/[^A-Za-z0-9 ]/, ' ').split
  parts.map { |p| p =~ /\A[A-Z0-9]+\z/ ? p : p.sub(/\A[a-z]/, &:upcase) }.join + '.swift'
end

used = {}
# Xcode requires unique file basenames per target: never reuse a name that
# already exists elsewhere in the module sources — prefix with the base name.
taken = Dir.glob(File.join(REPO_ROOT, '{App,Shared,Widget,CodexUsageKit/Sources}/**/*.swift'))
           .map { |f| File.basename(f) }
taken.delete(File.basename(abs))
chunks.each do |c|
  next if c[:file] # preamble chunk already named
  name = section_file_name(c[:title])
  name = "#{base}_#{name}" if taken.include?(name)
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
  # several sites in ONE chunk = overloads, promote all; sites across different
  # chunks would be ambiguous, skip
  next if sites.map(&:first).uniq.length > 1
  ci = sites.first[0]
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
  sites.each { |ci2, li, mod| promotions << [ci2, li, mod, name] }
end

# `private extension` members are file-scoped too; when a member is referenced
# by another section, promote the whole extension (extension promotion cannot
# collide — extensions declare no names).
ext_re = /^(private|fileprivate)\s+extension\s+[A-Za-z_]\w*/
member_re = /^\s+(?:@\w+\s+)*(?:private\s+|fileprivate\s+|public\s+|internal\s+)?(?:var|let|func)\s+([A-Za-z_]\w*)/
chunks.each_with_index do |c, ci|
  cl = c[:lines]
  cl.each_with_index do |l, li|
    next unless (m = l.match(ext_re))
    members = []
    depth = 0
    started = false
    (li...cl.length).each do |j|
      depth += cl[j].scan('{').count - cl[j].scan('}').count
      started = true if cl[j].include?('{')
      break if started && depth <= 0
      if started && j > li && (mm = cl[j].match(member_re))
        members << mm[1]
      end
    end
    next if members.empty?
    referenced = chunks.each_with_index.any? do |other, oi|
      next false if oi == ci
      other[:lines].any? { |l2| members.any? { |mem| l2 =~ /\b#{Regexp.escape(mem)}\b/ } }
    end
    promotions << [ci, li, m[1], "extension members: #{members.uniq.join(', ')}"] if referenced
  end
end

promotions.each do |ci, li, mod, _name|
  chunks[ci][:lines][li] = chunks[ci][:lines][li].sub(/^#{Regexp.escape(mod)}\s*/, '')
end

# Fixpoint: promoting a decl to internal exposes any private type its body or
# signature touches (e.g. a private result type). Promote those too, repeat.
loop do
  promoted_chunks = promotions.map(&:first).uniq
  extra = []
  declared.each do |name, sites|
    next if promotions.any? { |p| p[3] == name }
    sites.each do |ci, li, mod|
      next if promoted_chunks.include?(ci) == false
      # referenced inside a chunk that already has a promotion?
      next unless promoted_chunks.include?(ci)
      if chunks[ci][:lines].each_with_index.any? { |l, i| i != li && l =~ /\b#{Regexp.escape(name)}\b/ }
        extra << [ci, li, mod, name]
      end
    end
  end
  break if extra.empty?
  extra.each do |ci, li, mod, name|
    chunks[ci][:lines][li] = chunks[ci][:lines][li].sub(/^#{Regexp.escape(mod)}\s*/, '')
    promotions << [ci, li, mod, name]
    puts "  promoted to internal (transitive): #{name}"
  end
end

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
  File.write(File.join(outdir, c[:file]), (imports + c[:lines]).join("\n") + "\n")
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
