#!/usr/bin/env ruby
# frozen_string_literal: true

# extract_toplevel.rb <file> <DeclName> <outfile> [--keep-access]
#
# Moves a top-level type/func/extension declaration (found by name at column 0)
# out of <file> into <outfile> (with the same import header), promoting
# private/fileprivate to internal unless --keep-access.
#
#   ruby scripts/refactor/extract_toplevel.rb \
#     App/Providers/ProviderClient/GrokProvider/GrokUsageSnapshot.swift \
#     GrokUsageWindowMapper \
#     App/Providers/ProviderClient/GrokProvider/GrokUsageWindowMapper.swift

file, decl, outfile = ARGV[0], ARGV[1], ARGV[2]
keep_access = ARGV.include?('--keep-access')
abort 'usage: extract_toplevel.rb <file> <DeclName> <outfile> [--keep-access]' unless file && decl && outfile

lines = File.readlines(file)

# code-only view for brace counting (strings/comments blanked)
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

decl_re = /^(?:public |private |fileprivate |internal |nonisolated |final |@\w+\s+)*(?:struct|final class|class|enum|actor|extension|protocol|func|var|let)\s+#{Regexp.escape(decl)}\b/
start = lines.index { |l| l =~ decl_re }
abort "top-level decl #{decl} not found in #{file}" unless start
# expand upward over attribute/doc/MARK lines
start -= 1 while start.positive? && lines[start - 1] =~ /^(?:@\w+.*|\/\/\/.*|\/\/ MARK:.*)/
# brace-aware end: type/extension/func decls open a brace; a braceless top-level
# decl (e.g. `let x = ...`) ends right before the next top-level decl
depth = 0
opened = false
fin = nil
next_decl_re = /^(?:public |private |fileprivate |internal |nonisolated |final )*(?:struct|class|enum|actor|extension|protocol|func|var|let)\s/
(start...code.length).each do |i|
  depth += code[i].count('{') - code[i].count('}')
  opened = true if code[i].include?('{')
  if opened && depth <= 0
    fin = i
    break
  end
  if !opened && i > start && lines[i] =~ next_decl_re
    fin = i - 1
    break
  end
end
abort "could not find end of #{decl}" unless fin
block = lines[start..fin]
block = block.map { |l| keep_access ? l : l.sub(/^(?:public |private |fileprivate |internal )?((?:nonisolated |final )*)(?:private|fileprivate)\s+/, '\1\2') } unless keep_access

lines[start..fin] = nil
lines[start] = nil if lines[start] && lines[start].strip.empty?
lines.compact!
File.write(file, lines.join)

if File.exist?(outfile)
  # append mode: multiple decls into one file
  File.open(outfile, 'a') { |fh| fh.write("\n// MARK: - #{decl}\n\n" + block.join + "\n") }
else
  header = []
  File.readlines(file).each do |l|
    break if l =~ /^\/\/ MARK:/ || l =~ /^(?:public |private |fileprivate |internal |nonisolated )?(?:struct|final class|class|enum|actor|extension|func|var|let)\b/
    header << l
  end
  File.write(outfile, header.join + "\n// MARK: - #{decl}\n\n" + block.join + "\n")
end
puts "#{file}: moved #{decl} (#{fin - start + 1} lines) -> #{outfile}"
