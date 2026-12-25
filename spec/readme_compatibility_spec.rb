# frozen_string_literal: true

require "spec_helper"
require "pathname"
require "yaml"

# Issue #118 — the README's Compatibility table said Rails 7.0, 7.1, 7.2 and 8.0
# were tested while the CI matrix ran 7.2, 8.0 and 8.1. Nothing compared the
# two, so the table kept the matrix of an earlier year.
#
# This spec builds the version cells of the Ruby and Rails rows from the `rspec`
# job's matrix in `.github/workflows/ci.yml` and from the gemspec, and fails
# unless the table says exactly that:
#
#   Ruby   installs on >= <required_ruby_version>; tested on <the Ruby list>
#   Rails  tested on <the Rails list>
#
# The Rails row must also say the gemspec sets no Rails bound, and the gemspec
# must set none. The matrix may have no key but `ruby` and `rails`: an `include`
# or `exclude` changes the pairs CI tests, which these cells do not describe.
RSpec.describe "README.md Compatibility table", :story_23_118 do
  let(:root) { Pathname.new(File.expand_path("..", __dir__)) }
  let(:readme) { root.join("README.md").read }
  let(:workflow) { YAML.safe_load(root.join(".github/workflows/ci.yml").read, aliases: false) }
  let(:gemspec) { Gem::Specification.load(root.join("ruact.gemspec").to_s) }
  let(:cells) { workflow.dig("jobs", "rspec", "strategy", "matrix") || {} }

  # The gems whose dependency would put a bound on the Rails an app can use.
  let(:rails_gems) do
    %w[rails railties actioncable actionmailbox actionmailer actionpack actiontext actionview
       activejob activemodel activerecord activestorage activesupport]
  end

  let(:facts) do
    # A single ">= X"; anything else raises NoMatchingPatternError, naming it.
    gemspec.required_ruby_version.requirements => [[">=", ruby_floor]]
    {
      ruby: Array(cells["ruby"]).map(&:to_s),
      rails: Array(cells["rails"]).map(&:to_s),
      ruby_floor: ruby_floor.to_s.sub(/\A(\d+\.\d+)\.0\z/, '\1'),
      rails_bound: gemspec.runtime_dependencies.any? { |dependency| rails_gems.include?(dependency.name) }
    }
  end

  # "3.2", "3.2 and 3.3", "7.2, 8.0 and 8.1".
  def sentence(versions) = versions.size < 2 ? versions.join : "#{versions[0..-2].join(', ')} and #{versions.last}"

  # The cells of the table row named `label` in the Compatibility section, or nil.
  def compatibility_row(markdown, label)
    section = markdown[/^## Compatibility\n(.*?)(?=^## |\z)/m, 1].to_s
    line = section.each_line.find { |row| row.start_with?("| #{label} |") }
    line && line.split("|").map(&:strip).drop(1)
  end

  # Every discrepancy between the table in `markdown` and `facts`, as messages.
  def drift(markdown, facts)
    expected = {
      "Ruby" => "installs on >= #{facts[:ruby_floor]}; tested on #{sentence(facts[:ruby])}",
      "Rails" => "tested on #{sentence(facts[:rails])}"
    }
    problems = expected.filter_map do |label, cell|
      row = compatibility_row(markdown, label)
      next "the Compatibility table has no #{label} row" unless row
      next if row[1] == cell

      "the #{label} row's version cell is #{row[1].inspect}; expected #{cell.inspect}"
    end
    if facts[:rails_bound]
      problems << "the gemspec declares a Rails dependency; state the bound in the table, then change this spec"
    elsif !compatibility_row(markdown, "Rails").to_a[2].to_s.include?("The gemspec sets no Rails bound")
      problems << "the Rails row does not say \"The gemspec sets no Rails bound\""
    end
    bound = markdown[/Rails\s*(?:>=|<=|~>|>|<)\s*\d+(?:\.\d+)*/]
    problems << "the README states a Rails bound (#{bound.inspect}) the gemspec does not declare" if bound
    problems
  end

  it "reads a matrix of Ruby and Rails versions and nothing else" do
    expect(facts[:ruby]).not_to be_empty, "no Ruby list in jobs.rspec.strategy.matrix of ci.yml"
    expect(facts[:rails]).not_to be_empty, "no Rails list in jobs.rspec.strategy.matrix of ci.yml"
    expect(cells.keys - %w[ruby rails]).to be_empty, lambda {
      "jobs.rspec.strategy.matrix of ci.yml has #{(cells.keys - %w[ruby rails]).join(', ')} beside ruby and " \
        "rails, so CI may not test every Ruby x Rails pair the table states"
    }
  end

  it "lists exactly the Ruby and Rails versions the CI matrix tests, and what installs" do
    expect(drift(readme, facts)).to eq([]), lambda {
      "README.md disagrees with .github/workflows/ci.yml or ruact.gemspec:\n  #{drift(readme, facts).join("\n  ")}"
    }
  end

  describe "the comparison itself" do
    it "fails when the matrix or the gemspec changes" do
      aggregate_failures do
        expect(drift(readme, facts.merge(ruby: facts[:ruby] + ["9.9"]))).not_to be_empty
        expect(drift(readme, facts.merge(rails: facts[:rails].drop(1)))).not_to be_empty
        expect(drift(readme, facts.merge(ruby_floor: "9.9"))).not_to be_empty
        expect(drift(readme, facts.merge(rails_bound: true))).not_to be_empty
      end
    end

    it "fails when a cell only contains the expected text" do
      rails_cell = "tested on #{sentence(facts[:rails])}"
      aggregate_failures do
        ["installs on >= 7.2; #{rails_cell}", "un#{rails_cell}"].each do |cell|
          edited = readme.sub(/^\| Rails \|[^|]*\|/, "| Rails | #{cell} |")
          expect(drift(edited, facts)).to include(a_string_starting_with("the Rails row's version cell"))
        end
      end
    end

    it "fails when the README states a Rails bound elsewhere" do
      aggregate_failures do
        ["Rails >= 7.2", "Rails < 8.2"].each do |bound|
          expect(drift("#{readme}\nRequires #{bound}.\n", facts)).to include(a_string_including(bound.inspect))
        end
      end
    end
  end
end
