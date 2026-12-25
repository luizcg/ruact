# frozen_string_literal: true

require "spec_helper"
require "pathname"
require "yaml"

# Issue #118 — the README's Compatibility table said Rails 7.0, 7.1, 7.2 and 8.0
# were tested while the CI matrix ran 7.2, 8.0 and 8.1. Nothing compared the
# two, so the table kept the matrix of an earlier year.
#
# This spec reads the `rspec` job's matrix in `.github/workflows/ci.yml` and the
# gemspec, and fails when the Ruby or Rails row of the table says otherwise:
#
#   - the versions after "tested on" are exactly the matrix's, for each row;
#   - the Ruby row's "installs on >= X" is the gemspec's `required_ruby_version`;
#   - the Rails row says the gemspec sets no Rails bound while it sets none;
#   - the matrix has no key but `ruby` and `rails`: an `include` or `exclude`
#     changes the pairs CI tests, which this spec does not read.
#
# A version added to, removed from or changed in the matrix, a row that
# disappears, or a "tested on" that goes missing all fail. The examples under
# "the comparison itself" feed it such changes, so a comparison that stopped
# seeing them would fail too.
RSpec.describe "README.md Compatibility table", :story_23_118 do
  let(:root) { Pathname.new(File.expand_path("..", __dir__)) }
  let(:readme) { root.join("README.md").read }
  let(:workflow) { YAML.safe_load(root.join(".github/workflows/ci.yml").read, aliases: false) }
  let(:gemspec) { Gem::Specification.load(root.join("ruact.gemspec").to_s) }

  # The CI matrix, as `{ "ruby" => [...], "rails" => [...] }`.
  let(:matrix) do
    { "ruby" => Array(cells["ruby"]).map(&:to_s), "rails" => Array(cells["rails"]).map(&:to_s) }
  end

  let(:facts) do
    {
      matrix: matrix,
      ruby_requirement: gemspec.required_ruby_version,
      rails_bound: gemspec.runtime_dependencies.any? { |dependency| rails_gems.include?(dependency.name) }
    }
  end

  # The gems whose dependency would put a bound on the Rails an app can use.
  let(:rails_gems) { %w[rails railties actionpack actionview activesupport activerecord] }

  # The CI matrix as written.
  def cells = workflow.dig("jobs", "rspec", "strategy", "matrix") || {}

  # The cells of the table row named `label` in the Compatibility section, or
  # nil when the section or the row is not there.
  def compatibility_row(markdown, label)
    section = markdown[/^## Compatibility\n(.*?)(?=^## |\z)/m, 1]
    return nil unless section

    line = section.each_line.find { |row| row.match?(/\A\|\s*#{Regexp.escape(label)}\s*\|/) }
    return nil unless line

    line.strip.delete_prefix("|").delete_suffix("|").split("|").map(&:strip)
  end

  # The versions listed after "tested on", in the order written, or nil.
  def tested_versions(cell)
    list = cell[/tested on (\d+\.\d+(?:(?:,\s*|,?\s+and\s+)\d+\.\d+)*)/, 1]
    list&.scan(/\d+\.\d+/)
  end

  # Every discrepancy between the table in `markdown` and `facts`, as messages.
  def drift(markdown, facts)
    problems = []
    { "Ruby" => "ruby", "Rails" => "rails" }.each do |label, key|
      problems.concat(row_drift(markdown, label, facts[:matrix][key]))
    end
    problems.concat(ruby_requirement_drift(markdown, facts[:ruby_requirement]))
    problems.concat(rails_bound_drift(markdown, facts[:rails_bound]))
  end

  def row_drift(markdown, label, tested)
    return ["the CI matrix lists no #{label} version"] if tested.empty?

    row = compatibility_row(markdown, label)
    return ["the Compatibility table has no #{label} row"] unless row

    listed = tested_versions(row[1].to_s)
    return ["the #{label} row does not say which versions are \"tested on\""] unless listed

    # Any other version in the cell is a claim the matrix does not back. The
    # Ruby row's install floor is not a tested version, so it is left out; the
    # gemspec sets no Rails floor, so one on the Rails row is such a claim.
    cell = label == "Ruby" ? row[1].sub(/installs on >=\s*[\d.]+/, "") : row[1]
    named = cell.scan(/\d+\.\d+/).uniq.sort
    return [] if listed == tested && named == tested.sort

    ["the #{label} row lists #{row[1].inspect}, but the CI matrix tests #{tested.join(', ')}"]
  end

  def ruby_requirement_drift(markdown, requirement)
    row = compatibility_row(markdown, "Ruby")
    return [] unless row

    floor = row[1][/installs on >=\s*(\d+(?:\.\d+)*)/, 1]
    return [] if floor && requirement == Gem::Requirement.new(">= #{floor}")

    said = floor ? "says it installs on >= #{floor}" : "does not say \"installs on >= X\""
    ["the Ruby row #{said}, but the gemspec requires Ruby #{requirement}"]
  end

  def rails_bound_drift(markdown, rails_bound)
    row = compatibility_row(markdown, "Rails")
    return [] unless row

    says_unbounded = row.join(" ").include?("sets no Rails bound")
    return [] if says_unbounded == !rails_bound

    if rails_bound
      ["the gemspec now declares a Rails dependency, but the Rails row says it sets no Rails bound"]
    else
      ["the Rails row does not say that the gemspec sets no Rails bound"]
    end
  end

  it "reads a matrix with both Ruby and Rails versions in it" do
    expect(matrix["ruby"]).not_to be_empty, "no Ruby list in jobs.rspec.strategy.matrix of ci.yml"
    expect(matrix["rails"]).not_to be_empty, "no Rails list in jobs.rspec.strategy.matrix of ci.yml"
  end

  it "reads a matrix with no key but ruby and rails" do
    expect(cells.keys - %w[ruby rails]).to be_empty, lambda {
      "jobs.rspec.strategy.matrix of ci.yml has #{(cells.keys - %w[ruby rails]).join(', ')} beside ruby and " \
        "rails, so CI may not test every Ruby x Rails pair the table states; this spec reads only those two lists"
    }
  end

  it "lists exactly the Ruby and Rails versions the CI matrix tests, and what installs" do
    expect(drift(readme, facts)).to eq([]), lambda {
      "README.md disagrees with .github/workflows/ci.yml or ruact.gemspec:\n  " \
        "#{drift(readme, facts).join("\n  ")}"
    }
  end

  describe "the comparison itself" do
    def changed(facts, key, versions)
      facts.merge(matrix: facts[:matrix].merge(key => versions))
    end

    %w[ruby rails].each do |key|
      it "fails when a #{key} version joins the matrix" do
        expect(drift(readme, changed(facts, key, matrix[key] + ["9.9"]))).not_to be_empty
      end

      it "fails when a #{key} version leaves the matrix" do
        expect(drift(readme, changed(facts, key, matrix[key].drop(1)))).not_to be_empty
      end

      it "fails when a #{key} version in the matrix changes" do
        expect(drift(readme, changed(facts, key, matrix[key][0..-2] + ["9.9"]))).not_to be_empty
      end
    end

    %w[Ruby Rails].each do |label|
      it "fails when the #{label} row disappears" do
        without_row = readme.each_line.reject { |line| line.start_with?("| #{label} |") }.join
        expect(drift(without_row, facts)).to include("the Compatibility table has no #{label} row")
      end
    end

    it "fails on the row this table had before Issue #118" do
      before = readme.sub(/^\| Rails \|.*$/,
                          "| Rails | tested against 7.0, 7.1, 7.2 and 8.0 | every commit runs the full CI matrix; " \
                          "the gemspec sets no Rails bound |")
      expect(drift(before, facts)).not_to be_empty
    end

    it "fails when the gemspec's Ruby floor moves" do
      moved = Gem::Requirement.new(">= #{gemspec.required_ruby_version.requirements.first.last.bump}")
      expect(drift(readme, facts.merge(ruby_requirement: moved))).not_to be_empty
    end

    it "fails when the gemspec gains a Rails bound" do
      expect(drift(readme, facts.merge(rails_bound: true))).not_to be_empty
    end
  end
end
