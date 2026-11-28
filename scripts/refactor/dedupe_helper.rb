#!/usr/bin/env ruby
# frozen_string_literal: true

# dedupe_helper.rb <Qualifier> <name1,name2,...> [--lines a-b] [--keep-def] -- <file1> [file2...]
#
# For each file (optionally restricted to line range a-b, 1-based inclusive):
#   1. qualify call sites:  name(            -> Qualifier.name(
#                          Self.name(       -> Qualifier.name(
#                          .map(name) etc.  -> .map(Qualifier.name)
#      (definition lines containing "func <name>" are left alone)
#   2. unless --keep-def: remove the "private/fileprivate [static] func <name>(...)"
#      definition blocks (brace-aware), swallowing one trailing blank line.
#
# Example:
#   ruby scripts/refactor/dedupe_helper.rb JSONValueParsing numericValue,nonEmptyString -- \
#     App/Providers/ProviderClient/ChatgptLocalProviderClient.swift

qualifier = ARGV[0]
names = (ARGV[1] || '').split(',')
lines_idx = ARGV.index('--lines')
range = nil
if lines_idx
  a, b = ARGV[lines_idx + 1].split('-').map(&:to_i)
  range = (a..b)
end
keep_def = ARGV.include?('--keep-def')
sep = ARGV.index('--')
files = sep ? ARGV[(sep + 1)..] : []
abort 'usage: dedupe_helper.rb <Qualifier> <names> [--lines a-b] [--keep-def] -- <files...>' if qualifier.nil? || names.empty? || files.empty?

name_alt = names.map { |n| Regexp.escape(n) }.join('|')
call_re = /\b(?:Self\.)?(#{name_alt})\(/
ref_re = /\.(map|flatMap|compactMap|filter)\((#{name_alt})\)/
def_re = /^\s*(?:private|fileprivate)\s+(?:static\s+)?func (#{name_alt})\(/

files.each do |path|
  lines = File.readlines(path)
  changed = 0
  removed = 0
  out = []
  i = 0
  while i < lines.length
    lineno = i + 1
    l = lines[i]
    in_range = range.nil? || range.cover?(lineno)
    if in_range && l =~ def_re
      unless keep_def
        depth = 0
        started = false
        j = i
        while j < lines.length
          depth += lines[j].count('{') - lines[j].count('}')
          started = true if lines[j].include?('{')
          j += 1
          break if started && depth <= 0
        end
        j += 1 if lines[j] && lines[j].strip.empty?
        i = j
        removed += 1
        changed += 1
        next
      end
    end
    if in_range && l !~ /func (#{name_alt})\b/
      new_l = l.gsub(call_re) { "#{qualifier}.#{Regexp.last_match(1)}(" }
      new_l = new_l.gsub(ref_re) { ".#{Regexp.last_match(1)}(#{qualifier}.#{Regexp.last_match(2)})" }
      if new_l != l
        l = new_l
        changed += 1
      end
    end
    out << l
    i += 1
  end
  File.write(path, out.join) if changed > 0 || removed > 0
  puts "#{path}: #{changed} lines rewritten, #{removed} defs removed"
end
