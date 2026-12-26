require "open3"

# Runs an external command with an upper limit on how long it may take.
module BoundedCommand
  class TimedOut < StandardError; end

  # Returns [stdout, stderr, status] like Open3.capture3. No shell is
  # involved. The command runs in its own process group; if it has not
  # finished (and closed its output) after +timeout+ seconds, the whole group
  # is killed, so that helpers started by the command go with it, and TimedOut
  # is raised.
  def self.capture(*cmd, timeout:)
    # A lone string would be handed to a shell if it contained a space or a
    # shell character; the [path, argv0] form always executes the file itself.
    program, *arguments = cmd.map(&:to_s)

    Open3.popen3([ program, program ], *arguments, pgroup: true) do |stdin, stdout, stderr, wait_thr|
      stdin.close
      readers = [ stdout, stderr ].map { |io| Thread.new { io.read } }
      finished = false

      begin
        deadline = now + timeout
        finished = [ wait_thr, *readers ].all? { |thread| thread.join([ deadline - now, 0 ].max) }
        raise TimedOut, "#{File.basename(cmd.first.to_s)} did not finish within #{timeout} seconds" unless finished

        [ readers[0].value, readers[1].value, wait_thr.value ]
      ensure
        unless finished
          kill_process_group(wait_thr.pid)
          # The pipes are closed once the group is gone; do not wait on a
          # process that moved itself out of the group.
          readers.each { |reader| reader.join(1) || reader.kill }
        end
      end
    end
  end

  def self.kill_process_group(pid)
    Process.kill("KILL", -pid)
  rescue Errno::ESRCH, Errno::EPERM
    # Already gone
  end
  private_class_method :kill_process_group

  def self.now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
  private_class_method :now
end
