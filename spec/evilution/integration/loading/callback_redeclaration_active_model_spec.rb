# frozen_string_literal: true

require "active_model"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

# Applies a mutated validation the way a mutation run does -- the file is
# loaded, then its mutated source, neutralized, is evaluated under the same
# path -- against real ActiveModel.
RSpec.describe "CallbackRedeclaration with ActiveModel" do
  let(:lib) { File.expand_path("../../../../lib", __dir__) }

  let(:script) do
    <<~'RUBY'
      require "json"
      require "active_model"
      require "evilution/integration/loading/body_call_neutralizer"

      path, original, mutated, checks = ARGV
      source = File.read(path)
      load path

      line = source[0, source.index(original)].count("\n") + 1
      mutated_source = source.sub(original, mutated)
      offset = mutated_source.index(mutated) + mutated.length - 1
      neutralized = Evilution::Integration::Loading::BodyCallNeutralizer.new
                                                                     .call(mutated_source, keep_offset: offset,
                                                                                           keep_lines: line..line,
                                                                                           keep_source: original)
      eval(neutralized, TOPLEVEL_BINDING, path, 1) # rubocop:disable Security/Eval
      print JSON.generate(eval(checks)) # rubocop:disable Security/Eval
    RUBY
  end

  def apply(source, original, mutated, checks)
    run_script(source, script, original, mutated, checks)
  end

  def run_script(source, program, *args)
    Dir.mktmpdir("callback_redeclaration") do |dir|
      path = File.join(dir, "model.rb")
      File.write(path, source)
      out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", program, path, *args)
      raise "script failed: #{err}" unless status.success?

      [JSON.parse(out), err]
    end
  end

  def validator_snapshot(model)
    validators = model.validators.map { |validator| validator.options.fetch(:in) }
    accepted = [41, 0].map { |choice| model.new.tap { |vote| vote.choice = choice }.valid? }
    [validators, accepted, model.instance_variable_get(:@note)]
  end

  it "replaces the validator of a class in a namespace, whose options name the namespace's constants" do
    source = <<~RUBY
      module Shop
        KINDS = [true].freeze

        class Vote
          include ActiveModel::Validations
          attr_accessor :for_lift

          validates :for_lift, inclusion: { in: KINDS }
        end
      end
    RUBY

    result, err = apply(source, "validates :for_lift, inclusion: { in: KINDS }",
                        "validates :for_lift, inclusion: { in: [true, false] }",
                        "vote = Shop::Vote.new; vote.for_lift = false; [vote.valid?, Shop::Vote.validators.size]")

    expect([result, err]).to match([[true, 1], satisfy { |text| !text.include?("could not run") }])
  end

  it "leaves a subclass the validator its parent declares alike when its own registers none" do
    source = <<~RUBY
      class User
        include ActiveModel::Validations
        attr_accessor :email

        validates :email, presence: true
      end

      class Admin < User
        validates(:email, presence: true)
      end
    RUBY

    result, = apply(source, "validates(:email, presence: true)", "validates(:email, presence: false)",
                    "[Admin.new.valid?, Admin.validators.size, User.validators.size]")

    expect(result).to eq([false, 1, 1])
  end

  it "replaces and restores a validator when an earlier heredoc spans its declaration" do
    source = <<~RUBY.gsub("\n", "\r\n")
      class Vote
        include ActiveModel::Validations
        attr_accessor :choice

        @note ||= <<~NOTE; validates(
          Documentation café.
        NOTE
          :choice, inclusion: { in: [__LINE__, 41] })
      end
    RUBY

    redeclaration = Evilution::Integration::Loading::CallbackRedeclaration
    original_ledger = redeclaration.instance_variable_get(:@ledger)
    redeclaration.instance_variable_set(:@ledger, nil)

    Dir.mktmpdir("callback_redeclaration") do |dir|
      path = File.join(dir, "model.rb")
      File.write(path, source)
      namespace = Module.new
      namespace.module_eval(source, path, 1)
      model = namespace.const_get(:Vote, false)
      allow(Evilution::Integration::Loading::BodyCallNeutralizer).to receive(:preloaded_features).and_return(Set[path])

      subject = Evilution::AST::Parser.new.call(path).find { |entry| entry.kind == :callback }
      mutations = Evilution::Mutator::Operator::IntegerLiteral.new.call(subject, file_source: source)
      mutation = mutations.find { |entry| entry.mutated_slice.include?("[__LINE__, 0]") }

      original = [[[8, 41]], [true, false], "Documentation café.\n"]
      applied = [[[8, 0]], [false, true], "Documentation café.\n"]

      expect(validator_snapshot(model)).to eq(original)
      namespace.module_eval(mutation.eval_source, path, 1)
      expect(validator_snapshot(model)).to eq(applied)
      namespace.module_eval(mutation.restore_source, path, 1)
      expect(validator_snapshot(model)).to eq(original)
    end
  ensure
    redeclaration.instance_variable_set(:@ledger, original_ledger)
  end
end
