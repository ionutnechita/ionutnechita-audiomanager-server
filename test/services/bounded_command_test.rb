require "test_helper"

class BoundedCommandTest < ActiveSupport::TestCase
  include DashDirectories

  test "returns the output and exit status of a command that finishes in time" do
    script = write_script("cmd", "echo out; echo err >&2; exit 3")

    stdout, stderr, status = BoundedCommand.capture(script, timeout: 10)

    assert_equal "out\n", stdout
    assert_equal "err\n", stderr
    assert_equal 3, status.exitstatus
  end

  test "reads output larger than a pipe buffer from both streams" do
    script = write_script("cmd", "head -c 300000 /dev/zero; head -c 300000 /dev/zero >&2")

    stdout, stderr, status = BoundedCommand.capture(script, timeout: 10)

    assert_equal 300_000, stdout.bytesize
    assert_equal 300_000, stderr.bytesize
    assert status.success?
  end

  test "never hands the command to a shell, even without arguments" do
    marker = File.join(@tmp_root, "pwned")
    FileUtils.mkdir_p(File.join(@tmp_root, "my tools; touch #{marker};"))
    script = write_script("my tools; touch #{marker};/cmd", "echo ran")

    stdout, _stderr, status = BoundedCommand.capture(script, timeout: 10)

    assert_equal "ran\n", stdout
    assert status.success?
    assert_not File.exist?(marker)
  end

  test "raises for a command that does not exist" do
    assert_raises(Errno::ENOENT) { BoundedCommand.capture(File.join(@tmp_root, "missing"), timeout: 10) }
  end

  test "kills the command and the processes it started when the time is up" do
    marker = File.join(@tmp_root, "survived")
    script = write_script("cmd", "(sleep 1; touch '#{marker}') &\nsleep 30")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    assert_raises(BoundedCommand::TimedOut) { BoundedCommand.capture(script, timeout: 0.2) }

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
    sleep 1.5
    assert_not File.exist?(marker), "a child of the command outlived the timeout"
  end
end
