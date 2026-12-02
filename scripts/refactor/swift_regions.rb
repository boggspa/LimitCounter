# frozen_string_literal: true

# Preserve the compilation branches of imports and extracted declarations,
# including an #elseif or #else that needs the preceding branches to be empty.
module SwiftRegions
  def self.stack(lines)
    branches = []
    lines.each do |line|
      case line.strip
      when /\A#if\s/ then branches << [line.strip]
      when /\A#(?:elseif\s|else\b)/
        abort 'unmatched Swift conditional branch' if branches.empty?
        branches.last << line.strip
      when /\A#endif\b/
        abort 'unmatched Swift #endif' if branches.empty?
        branches.pop
      end
    end
    branches
  end

  def self.wrap(lines, range)
    before = stack(lines.take(range.begin))
    after = stack(lines.take(range.end + 1))
    abort 'extraction crosses a Swift conditional branch' unless before == after
    before.flatten.map { |line| line + "\n" } + lines[range] + ["#endif\n"] * before.length
  end

  def self.imports(lines)
    lines.each_index.select { |i| lines[i].match?(/^\s*(?:@\w+\s+)*import\s/) }
         .flat_map { |i| wrap(lines, i..i) }.join
  end

  def self.extension_header(lines, type)
    declaration = lines.find { |l| l.match?(/\b(?:struct|class|actor|enum|extension)\s+#{Regexp.escape(type)}\b/) }
    modifier = declaration&.match?(/\bnonisolated\b/) ? 'nonisolated ' : ''
    "#{modifier}extension #{type} {\n"
  end
end
