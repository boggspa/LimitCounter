#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative 'swift_regions'

# extract_ext_members.rb <file> <Type> <outfile> <member1,member2,...>
#
# Like extract_members.rb, but for files that only contain `extension Type { ... }`
# (no type declaration in the file). Moves the named members out of the extension
# in <file> into a fresh `extension Type { ... }` in <outfile> (same import header).
# Access control on moved decls is unchanged (extension members are already internal).
#
#   ruby scripts/refactor/extract_ext_members.rb \
#     App/Providers/CodexTelemetryProviderClient/CodexTelemetryProviderClient/CodexTelemetryProviderClient+Parsing.swift \
#     CodexTelemetryProviderClient \
#     .../CodexTelemetryProviderClient+ParsingRecords.swift \
#     parseRecord,parseSessionTokenCountRecord

file, type, outfile = ARGV[0], ARGV[1], ARGV[2]
names = (ARGV[3] || '').split(',')
abort 'usage: extract_ext_members.rb <file> <Type> <outfile> <member1,member2,...>' unless file && type && outfile && names.any?

lines = File.readlines(file)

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

ranges = []
names.each do |name|
  re = /^    (?:public |private |fileprivate |static |final |nonisolated |@\w+\(.*\)\s+|@\w+\s+)*(?:func|var|let|init|struct|enum|class)\s+#{Regexp.escape(name)}\b/
  start = lines.index { |l| l =~ re }
  abort "member #{name} not found in #{file}" unless start
  depth = 0
  opened = false
  fin = nil
  (start...code.length).each do |i|
    # braces, brackets and parens all count: a braceless `let` spanning a
    # multiline array literal must still end where its brackets close
    depth += code[i].count('{') + code[i].count('[') + code[i].count('(')
    depth -= code[i].count('}') + code[i].count(']') + code[i].count(')')
    opened = true if code[i].match?(/[{(\[]/)
    if opened && depth <= 0
      fin = i
      break
    end
  end
  abort "could not find end of #{name}" unless fin
  start -= 1 while start.positive? && lines[start - 1].match?(/^    (?:@\w+|\/\/\/)/)
  ranges << (start..fin)
end
ranges.sort_by!(&:begin)
ranges.each_cons(2) { |a, b| abort 'overlapping Swift members' if b.begin <= a.end }
header = SwiftRegions.imports(lines) + "\n" + SwiftRegions.extension_header(lines, type)
moved = ranges.flat_map { |range| SwiftRegions.wrap(lines, range) }.join
ranges.reverse_each { |range| lines.slice!(range) }
File.write(outfile, header + moved + "}\n")
File.write(file, lines.join)
puts "#{file}: moved #{names.join(', ')} -> #{outfile}"
