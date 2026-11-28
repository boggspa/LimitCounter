#!/usr/bin/env ruby
# frozen_string_literal: true

# extract_members.rb <file> <Type> <outfile> <member1,member2,...>
#
# Moves named members of a top-level type into `extension Type { ... }` in a new
# file (same imports as the original). Access control: `private`/`fileprivate`
# on the moved declarations is dropped (internal), and any still-private member
# of the main file that the moved code references is promoted to internal too,
# because cross-file extension access requires internal visibility.
#
#   ruby scripts/refactor/extract_members.rb \
#     App/Views/SettingsView/ProviderCredentialView/ProviderCredentialView.swift \
#     ProviderCredentialView \
#     App/Views/SettingsView/ProviderCredentialView/ProviderCredentialView+Actions.swift \
#     saveCredential,loadExisting
#   ruby scripts/refactor/add_swift_file.rb <outfile> --sibling <file>

file, type, outfile = ARGV[0], ARGV[1], ARGV[2]
names = (ARGV[3] || '').split(',')
abort 'usage: extract_members.rb <file> <Type> <outfile> <members...>' unless file && type && outfile && names.any?

lines = File.readlines(file)

# code-only view of the file for brace counting: strings (incl. raw #"..."# and
# multiline """...""") and comments blanked out, so braces inside them don't count
def clean_lines(lines)
  out = []
  in_multi = false
  lines.each do |l|
    if in_multi
      if l.include?('"""')
        in_multi = false
        l = l.sub(/^.*?"""/, '')
      else
        out << ''
        next
      end
    end
    while l.include?('"""')
      head, rest = l.split('"""', 2)
      if rest && rest.include?('"""')
        _mid, tail = rest.split('"""', 2)
        l = head + '""' + tail
      else
        l = head + '""'
        in_multi = true
      end
    end
    l = l.gsub(/#"(?:[^"#]|"(?!#))*"#/, '""')
    l = l.gsub(/"(?:\\.|[^"\\])*"/, '""')
    l = l.gsub(%r{//.*$}, '')
    out << l
  end
  out
end
code = clean_lines(lines)

# locate the top-level type declaration
type_idx = lines.index { |l| l =~ /^(?:public |private |fileprivate |internal )?(?:final )?(?:struct|final class|class|enum|actor)\s+#{Regexp.escape(type)}\b/ }
abort "type #{type} not found in #{file}" unless type_idx

# find end of type (brace aware, on the cleaned view)
depth = 0
started = false
type_end = nil
(type_idx...code.length).each do |i|
  depth += code[i].count('{') - code[i].count('}')
  started = true if code[i].include?('{')
  if started && depth <= 0
    type_end = i
    break
  end
end
abort "could not find end of #{type}" unless type_end

DECL = /(?:var|let|func|init|subscript|deinit|typealias|associatedtype|struct|enum|class|protocol|case)/
MODS = /(?:(?:private|fileprivate|internal|public|open|static|final|class|nonisolated|required|override|mutating)\s+)*/
PRE = /(?:@\w+(?:\([^)]*\))?\s+)*#{MODS}/
# strip a leading private/fileprivate even when more modifiers follow (private static let)
STRIP = /^(    (?:@\w+(?:\([^)]*\))?\s+)*)(?:private(?:\(set\))?|fileprivate(?:\(set\))?)\s+(?=(?:(?:static|final|class|nonisolated)\s+)*#{DECL}\b)/

header_re = ->(name) { /^    #{PRE}#{DECL}\s+#{Regexp.escape(name)}\b/ }
prefix_re = /^    (?:@\w+|\/\/\/|\/\/ MARK:)/

# collect member blocks inside the type: [start..end] line ranges
# (all overloads of a name are moved together)
body = (type_idx + 1...type_end).to_a
ranges = []
names.each do |name|
  found = false
  body.each do |h|
    next unless lines[h] =~ header_re.call(name)
    found = true
    # expand upward over attribute/doc/MARK lines
    start = h
    start -= 1 while start - 1 > type_idx && lines[start - 1] =~ prefix_re
    # downward: consume declaration lines until the body opens; if no body
    # ever opens (braceless one-liner like `private static let x = 80`), the
    # member ends at the line before the next member header
    d = 0
    e = nil
    j = h
    while j < type_end
      cl = code[j]
      if d == 0 && !cl.include?('{')
        if j > h && lines[j] =~ /^    (?:@\w+(?:\([^)]*\))?\s+)*#{MODS}#{DECL}\s/
          e = j - 1
          break
        end
        if j > h && lines[j].strip.empty? && lines[j + 1] && lines[j + 1] =~ /^    (?:@\w+|\/\/)/
          e = j - 1
          break
        end
        j += 1
        next
      end
      d += cl.count('{') - cl.count('}')
      j += 1
      if d <= 0
        e = j - 1
        break
      end
    end
    e ||= type_end - 1
    ranges << (start..e)
  end
  abort "member #{name} not found in #{type}" unless found
end

# sort ranges, ensure no overlap
ranges.sort_by!(&:first)
ranges.each_cons(2) { |a, b| abort "overlapping member blocks #{a} #{b}" if b.first <= a.last }

moved = ranges.map { |r| lines[r] }.flatten
moved_text = moved.join

# promote access keyword on moved declaration lines
moved = moved.map do |l|
  l.sub(STRIP, '\1')
end

# collect remaining private member names in main file, promote those referenced by moved code
main_ranges = ((type_idx + 1...type_end).to_a - ranges.flatten)
private_members = {} # name -> line index
main_ranges.each do |i|
  if (m = lines[i].match(/^    #{PRE}(?:#{DECL})\s+(\w+)/)) && lines[i] =~ /\b(?:private|fileprivate)\b/
    private_members[m[1]] = i
  end
end
promoted = []
private_members.each do |name, i|
  next unless moved_text =~ /\b#{Regexp.escape(name)}\b/
  lines[i] = lines[i].sub(STRIP, '\1')
  promoted << name
end

# remove moved blocks (plus one trailing blank line) from main file
remove = ranges.map { |r| r.to_a }.flatten
remove.each do |i|
  lines[i] = nil
end
# swallow one blank line right after each removed block
ranges.each do |r|
  j = r.last + 1
  lines[j] = nil if lines[j] && lines[j].strip.empty?
end
lines.compact!

# write extension file: copy leading import/#if/comment header of original
src = File.readlines(file)
header = []
src.each do |l|
  break if l =~ /^\/\/ MARK:/ || l =~ /^(?:public |private |internal )?(?:struct|final class|class|enum|actor|func|var|let)\b/
  header << l
end
File.write(outfile, header.join + "\n// MARK: - #{type} (extension)\n\nextension #{type} {\n" + moved.join + "}\n")

File.write(file, lines.join)
if moved_text.scan(/^\s*#if/).length != moved_text.scan(/^\s*#endif/).length
  puts "  WARNING: moved blocks contain an unbalanced #if/#endif — wrap the extension body accordingly"
end
puts "#{file}: moved #{ranges.length} blocks (#{ranges.map { |r| r.last - r.first + 1 }.sum} lines) -> #{outfile}"
puts "  promoted in main file: #{promoted.join(', ')}" unless promoted.empty?
puts "  moved members: #{names.join(', ')}"
