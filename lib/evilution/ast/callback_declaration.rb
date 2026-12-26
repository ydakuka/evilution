# frozen_string_literal: true

require "prism"
require_relative "../ast"
require_relative "literal_callable"
require_relative "heredoc_span"
require_relative "parse_cache"

# The callables written out in a callback or validation declaration of a
# class body:
#
#   validate :credit_limit, if: -> { paid? && total.positive? }
#   validates :title, presence: true, unless: [-> { draft? }, :imported?]
#   before_save { self.slug = title.parameterize }
#   after_commit -> { notify }, on: :create
#
# That is the condition given to `if:` / `unless:`, and the callback itself
# when it is a block or a lambda. A condition or callback named by a symbol
# is a method, and a subject of its own already.
#
# So are the options of a declaration: `inclusion: { in: [true] }` and
# `if: :lift_round?` above decide what the validation checks and when, as
# much as a condition written out does.
#
# Declarations are recognised by name -- `validate`, `validates`,
# `validates_*`, `before_*`, `after_*`, `around_*` -- and only receiver-less,
# directly in a class body: that is the call the mutated file re-runs.
module Evilution::AST::CallbackDeclaration
  # body: the node holding the callable's body. declaration: the call it is
  # written in. label: how the declaration reads, for naming the subject.
  Callable = Data.define(:body, :declaration, :label) do
    # What mutations go into.
    def node = body
  end

  # arguments: the declaration's argument list, options and all.
  Options = Data.define(:arguments, :declaration, :label) do
    # What mutations go into.
    def node = arguments
  end

  # A call may start on the line of an earlier heredoc opener and finish
  # past its terminator. When replayed on its own, it needs the lexer to
  # skip those lines again. A dummy heredoc preserves line continuations
  # and multiline literals, and its discarded body runs no foreign code.
  class Replay
    MARKER = "EVILUTION_HEREDOC"
    OPENER = "if false; <<'#{MARKER}'; end; ".freeze
    private_constant :MARKER, :OPENER

    def initialize(file_path, file_source)
      @file_path = file_path
      @file_source = file_source
    end

    def source_for(source, offset)
      bytes = source.b
      newline = bytes.index("\n")
      return source unless newline && heredoc_opener_before?(offset)

      start = newline + 1
      finish = pending_end(offset + start, offset + bytes.bytesize) - offset
      return source if finish == start

      replace_bodies(bytes, start...finish).force_encoding(source.encoding)
    end

    private

    def heredoc_opener_before?(offset)
      line_start = offset
      line_start -= 1 while line_start.positive? && @file_source.getbyte(line_start - 1) != 10
      @file_source.byteslice(line_start...offset).include?("<<")
    end

    def replace_bodies(bytes, range)
      newlines = bytes.byteslice(range).scan(/\r?\n/)
      terminator_ending = newlines.pop
      "#{OPENER}#{bytes.byteslice(0, range.begin)}#{newlines.join}#{MARKER}#{terminator_ending}#{bytes.byteslice(range.end..)}"
    end

    # Only bodies pending at the declaration's first newline belong here.
    # An enclosing heredoc can start before it and contain real Ruby code.
    def pending_end(start, limit)
      finish = start
      bodies.each do |body|
        next if body.begin < start
        break if body.begin > finish || body.end > limit

        finish = [finish, body.end].max
      end
      finish
    end

    def bodies
      tree = Evilution::AST::ParseCache.tree_for(@file_path, @file_source)
      Evilution::AST::HeredocSpan.body_ranges(tree)
    end
  end

  NAME = /\A(?:validate|validates|validates_\w+|(?:before|after|around)_\w+)\z/
  CONDITIONS = %w[if unless].freeze
  private_constant :NAME, :CONDITIONS

  # The callables of every callback declaration among a class body's direct
  # statements.
  def self.in_body(body)
    declarations_in(body).flat_map { |declaration| callables(declaration) }
  end

  # The declarations among a class body's direct statements that are given
  # options -- `key: value` pairs, written without braces -- with their
  # argument lists. Options passed only as a double splat are not written out
  # here, and a hash in braces is a positional argument, not options.
  def self.options_in(body)
    declarations_in(body).select { |declaration| options?(declaration) }.map do |declaration|
      Options.new(arguments: declaration.arguments, declaration: declaration, label: label_of(declaration))
    end
  end

  def self.declarations_in(body)
    statements = body.is_a?(Prism::BeginNode) ? body.statements : body
    return [] unless statements.is_a?(Prism::StatementsNode)

    statements.body.select { |node| match?(node) }
  end

  # Whether node is a callback declaration that can be run again on its own.
  # One holding a heredoc cannot be wrapped on its own lines, and is left out.
  def self.match?(node)
    node.is_a?(Prism::CallNode) && node.receiver.nil? && NAME.match?(node.name.to_s) && !heredoc?(node)
  end

  def self.callables(declaration)
    label = label_of(declaration)
    bodies_of(declaration).map { |body| Callable.new(body: body, declaration: declaration, label: label) }
  end

  # `validate :credit_limit, if: ...` reads as `validate(:credit_limit)`; a
  # declaration naming nothing, as its own name.
  def self.label_of(declaration)
    named = arguments_of(declaration).find { |argument| argument.is_a?(Prism::SymbolNode) }
    named ? "#{declaration.name}(:#{named.unescaped})" : declaration.name.to_s
  end

  def self.bodies_of(declaration)
    arguments = arguments_of(declaration)
    bodies = arguments.filter_map { |argument| Evilution::AST::LiteralCallable.body_of(argument) }
    bodies.concat(condition_bodies(arguments.last))
    bodies << declaration.block if declaration.block.is_a?(Prism::BlockNode)
    bodies
  end

  # `if: -> { }` and `unless: [-> { }, :named]` alike.
  def self.condition_bodies(keywords)
    return [] unless keywords.is_a?(Prism::KeywordHashNode)

    keywords.elements.select { |pair| condition?(pair) }.flat_map do |pair|
      values = pair.value.is_a?(Prism::ArrayNode) ? pair.value.elements : [pair.value]
      values.filter_map { |value| Evilution::AST::LiteralCallable.body_of(value) }
    end
  end

  def self.condition?(pair)
    pair.is_a?(Prism::AssocNode) && pair.key.is_a?(Prism::SymbolNode) && CONDITIONS.include?(pair.key.unescaped)
  end

  def self.options?(declaration)
    options = arguments_of(declaration).last
    options.is_a?(Prism::KeywordHashNode) && options.elements.any?(Prism::AssocNode)
  end

  def self.arguments_of(call)
    call.arguments ? call.arguments.arguments : []
  end

  def self.heredoc?(node)
    return true if node.respond_to?(:heredoc?) && node.heredoc?

    node.compact_child_nodes.any? { |child| heredoc?(child) }
  end

  private_class_method :declarations_in, :options?, :callables, :label_of, :bodies_of,
                       :condition_bodies, :condition?, :arguments_of, :heredoc?
end
