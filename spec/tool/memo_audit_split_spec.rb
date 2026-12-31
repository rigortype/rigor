# frozen_string_literal: true

# CI's split memo audit (`tool/memo_audit_split.rb`). These pin what keeps the split a gate. Every file
# lands in exactly one part, the parts stay balanced, and a part that fails fails the whole run with its
# output kept. A regression in the first would print a green audit that skipped files.
#
# Unit test only: requiring the script defines {MemoAuditSplit} without running it.
require "rbconfig"
require "stringio"
require "tmpdir"
require "spec_helper"

require_relative "../../tool/memo_audit_split"

RSpec.describe "tool/memo_audit_split.rb" do
  describe ".parts" do
    let(:sizes) { { "a.rb" => 50, "b.rb" => 40, "c.rb" => 30, "d.rb" => 20, "e.rb" => 10, "f.rb" => 10 } }

    def parts(count) = MemoAuditSplit.parts(sizes.keys.shuffle(random: Random.new(1)), count, size: sizes.to_proc)

    it "puts every file in exactly one part" do
      expect(parts(3).flatten).to match_array(sizes.keys)
    end

    it "deals the largest files first to the lightest part" do
      expect(parts(3)).to eq([%w[a.rb f.rb], %w[b.rb e.rb], %w[c.rb d.rb]])
    end

    it "makes no empty part when there are fewer files than parts" do
      expect(parts(10).size).to eq(sizes.size)
    end
  end

  describe ".shared" do
    it "gives every part to exactly one share, under its own number" do
      parts = [%w[a.rb], %w[b.rb], %w[c.rb], %w[d.rb], %w[e.rb]]
      shares = (1..2).map { |index| MemoAuditSplit.shared(parts, index, 2) }

      expect(shares.map(&:keys)).to eq([[1, 3, 5], [2, 4]])
      expect(shares.reduce(:merge).sort.map(&:last)).to eq(parts)
    end
  end

  describe ".main" do
    let(:root) { Dir.mktmpdir("memo-audit-split") }

    after { FileUtils.rm_rf(root) }

    # Each part runs a short Ruby program instead of the audit. It prints the audit switch it inherited and
    # its files' names, exits 1 when it holds `bad.rb`, and kills itself when it holds `killed.rb`.
    def run_with(names, count, *options)
      names.each { |name| File.write(File.join(root, name), "x = 1\n") }
      program = <<~'RUBY'
        n = ARGV.map { File.basename(_1) }
        puts "audit=#{ENV.fetch('RIGOR_MEMO_AUDIT', nil)}", n.join(" ")
        Process.kill(:KILL, $$) if n.include?("killed.rb")
        exit(n.include?("bad.rb") ? 1 : 0)
      RUBY
      fake = ->(part) { [RbConfig.ruby, "-e", program, *part] }
      allow(MemoAuditSplit).to receive(:audit_command) { |part, _config| fake.call(part) }
      out = StringIO.new
      status = MemoAuditSplit.main(["--config", ".rigor.gates.yml", "--parts", count.to_s, *options, root], out: out)
      [status, out.string]
    end

    it "passes when every part passes and prints each part's output under its header" do
      status, output = run_with(%w[a.rb b.rb], 2)

      expect(status).to eq(0)
      expect(output).to match(%r{\A== memo audit part 1/2: 1 files, \d+s, exit 0\naudit=1\na\.rb\n})
      expect(output).to include("== memo audit part 2/2: 1 files, ")
    end

    it "fails when one part fails and keeps the other parts' output" do
      status, output = run_with(%w[bad.rb good.rb], 2)

      expect(status).to eq(1)
      expect(output).to include("exit 1\naudit=1\nbad.rb\n", "exit 0\naudit=1\ngood.rb\n")
    end

    it "runs only its share, numbered among all the parts" do
      status, output = run_with(%w[a.rb b.rb c.rb d.rb], 4, "--share", "2/2")

      expect(status).to eq(0)
      expect(output.scan(%r{^== memo audit part (\d/\d)}).flatten).to eq(%w[2/4 4/4])
    end

    it "refuses a share that names no part" do
      ["0/2", "3/2", "2/2"].each do |share|
        expect { expect(run_with(%w[a.rb], 1, "--share", share).first).to eq(2) }.to output(/share/).to_stderr
      end
    end

    it "runs every part with the audit switched on" do
      _, output = run_with(%w[a.rb b.rb c.rb], 3)

      expect(output.scan(/^audit=1$/).size).to eq(3)
    end

    it "fails when a signal ends a part, and names the signal" do
      status, output = run_with(%w[good.rb killed.rb], 2)

      expect(status).to eq(1)
      expect(output).to include("killed by KILL")
    end

    it "refuses a directory with no files beside one that has them" do
      File.write(File.join(root, "a.rb"), "x = 1\n")
      missing = File.join(root, "missing")

      expect { expect(MemoAuditSplit.main(["--config", "x", root, missing])).to eq(2) }
        .to output(/no \.rb files under #{Regexp.escape(missing)}/).to_stderr
    end

    it "passes the configuration to every part" do
      expect(MemoAuditSplit.audit_command(%w[a.rb], ".rigor.gates.yml"))
        .to eq([RbConfig.ruby, "exe/rigor", "check", "--no-cache", "--workers", "0", "--config", ".rigor.gates.yml",
                "a.rb"])
    end

    it "refuses to run without a configuration" do
      expect { expect(MemoAuditSplit.main([root])).to eq(2) }.to output(/--config is required/).to_stderr
    end

    it "refuses to run over no files" do
      expect { expect(run_with([], 2).first).to eq(2) }.to output(/no \.rb files/).to_stderr
    end
  end
end
