# frozen_string_literal: true

require "ripper"

# Finds the calls that turn text into running code, a constant, or an object: eval and its instance/class/module
# forms, constantize and const_get, and Marshal, YAML and Psych loading. It reads Ruby with Ripper, so a comment, a
# string, or a heredoc that mentions one is not a call, while a call is found however it is spelled (bare, with a
# receiver, with `&.`, with or without parentheses), and so is the method's name as a Symbol literal
# (`send(:eval, ...)`, `&:eval`). It does not follow a name built or held elsewhere (a String passed to `send`, a
# constant aliased to `Marshal`, `Marshal.method(:load)`, `%i[eval]`), nor `ERB#result` or `JSON.parse` with `create_additions`,
# which are for review.
# `safe_load` and a method that is merely named `eval` (a `def`) are not calls to these.
module DynamicEvaluation
  class ParseError < ArgumentError
  end
  Finding = Struct.new(:name, :line)

  # Flagged on any receiver, as a call or as a Symbol.
  METHODS = %w[eval instance_eval class_eval module_eval constantize safe_constantize const_get].freeze

  # Flagged only on these constants; `safe_load` (and `YAML.safe_load_file`) is the safe spelling and is not here.
  LOADERS = %w[load restore load_file load_stream unsafe_load unsafe_load_file].freeze
  LOADER_RECEIVERS = %w[Marshal YAML Psych JSON].freeze

  RULE = <<~TEXT
    Model and provider output is data: Squishling never evaluates it, turns it into a constant, or deserializes it
    (eval, instance_eval, class_eval, module_eval, constantize, const_get, and Marshal, YAML or Psych loading).
    If the text this call reads can come from a model reply, a provider error body, or the environment, do not
    make it. Only if it is the developer's own code or a name Squishling wrote, add the file and call to `allowed` in
    spec/squishling/dynamic_evaluation_spec.rb with a comment saying why it is not model text. See the Design
    invariants in AGENTS.md.
  TEXT

  module_function

  # The Findings in Ruby source, in order. Raises ParseError for source Ripper can't parse, so a syntax error
  # can't hide a call.
  def scan(source)
    tree = Ripper.sexp(source) or raise ParseError, "source does not parse"
    found = []
    walk(tree, found)
    found
  end

  # { relative path => [Finding, ...] } for every Ruby file under the directories, calls only (a file with none is
  # left out).
  def scan_files(root, directories)
    paths = directories.flat_map { |directory| Dir.glob("#{directory}/**/*.{rb,rake}", base: root) }
    found = paths.sort.to_h { |path| [path, scan_file(File.join(root, path), path)] }
    found.reject { |_, calls| calls.empty? }
  end

  # scan, naming the file when it does not parse. The encoding is explicit: Ruby source is UTF-8 whatever the locale.
  def scan_file(full_path, name)
    scan(File.read(full_path, encoding: "UTF-8"))
  rescue ParseError => e
    raise ParseError, "#{name}: #{e.message}"
  end

  # What the findings say beyond `allowed` ({ path => { name => count } }): the calls in a file that has more of a name
  # than it is allowed, and the allowed entries that have none to excuse (an allowed entry must be exact, so one that
  # outlives its call can't excuse a new one).
  def audit(findings, allowed)
    unexpected = findings.flat_map { |path, found| over(path, found, allowed.fetch(path, {})) }
    stale = allowed.flat_map { |path, names| under(path, findings.fetch(path, []), names) }
    [unexpected, stale]
  end

  def over(path, found, names)
    found.group_by(&:name).flat_map do |name, calls|
      calls.size > names.fetch(name, 0) ? calls.map { |call| "#{path}:#{call.line}: #{name}" } : []
    end
  end

  def under(path, found, names)
    names.filter_map do |name, count|
      seen = found.count { |call| call.name == name }
      "#{path}: allows #{count} #{name}, has #{seen}" unless seen == count
    end
  end

  def walk(node, found)
    return unless node.is_a?(Array)

    finding = match(node)
    found << finding if finding
    node.each { |child| walk(child, found) }
  end

  def match(node)
    case node
    in [:call | :command_call, receiver, _, [:@ident, name, [line, _]], *]
      Finding.new(name, line) if flagged?(name, receiver)
    else bare_finding(node)
    end
  end

  # A call with no receiver (`eval x`), or a Symbol literal naming the method (`:eval`, `:"eval"`).
  def bare_finding(node)
    case bare_token(node)
    in [:@ident | :@tstring_content, name, [line, _]] then Finding.new(name, line) if METHODS.include?(name)
    else nil
    end
  end

  def bare_token(node)
    case node
    in [:fcall | :vcall | :command | :symbol, token, *] then token
    in [:dyna_symbol, [:string_content, _]] then node.dig(1, 1)
    else nil
    end
  end

  def flagged?(name, receiver)
    METHODS.include?(name) || (LOADERS.include?(name) && LOADER_RECEIVERS.include?(constant_name(receiver)))
  end

  # The name of a constant receiver (`Marshal`, `::Marshal`, or the last of `Foo::Marshal`), nil for anything else.
  def constant_name(receiver)
    case receiver
    in [:var_ref | :top_const_ref | :const_path_ref, *, [:@const, name, _]] then name
    else nil
    end
  end
end
