module LLVMNinja
  def self.wait_for_ninja(pid, seconds)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    loop do
      result = Process.waitpid2(pid, Process::WNOHANG)
      return result.last if result

      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return if remaining <= 0

      sleep [remaining, 5].min
    end
  end

  def self.session_members(session)
    processes = IO.popen(["/bin/ps", "-ax", "-o", "pid=", "-o", "stat="], &:read)
    raise "Cannot list LLVM build processes" unless $?.success?

    processes.lines.filter_map do |line|
      process, state = line.split
      next if !state || state.start_with?("Z")

      pid = Integer(process, 10)
      pid if Process.getsid(pid) == session
    rescue Errno::ESRCH
      nil
    end
  end

  def self.signal_process(signal, pid, session: nil)
    return false if session && Process.getsid(pid) != session

    Process.kill(signal, pid)
    true
  rescue Errno::ESRCH
    false
  end

  def self.stop(pid)
    signal_process("INT", -pid)
    status = wait_for_ninja(pid, 90)
    members = session_members(pid)
    return [status, false] if status && members.empty?

    puts "LLVM compilation deadline reached; stopping remaining build processes"
    members.each { |member| signal_process("KILL", member, session: pid) unless member == pid }
    status ||= wait_for_ninja(pid, 10)

    forced = false
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    loop do
      members = session_members(pid)
      return [status, forced] if status && members.empty?
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        raise "LLVM build processes did not stop after SIGKILL"
      end

      members.each do |member|
        sent = signal_process("KILL", member, session: pid)
        forced = true if member == pid && sent
      end
      sleep 0.2 if status
      status ||= wait_for_ninja(pid, 1)
    end
  end

  def self.compile(directory, log, deadline)
    remaining = deadline - Time.now.to_i
    raise "LLVM setup exhausted the compilation budget" unless remaining.positive?

    cache = (directory/"CMakeCache.txt").read
    ninja = cache[/^CMAKE_MAKE_PROGRAM:FILEPATH=(.+)$/, 1]
    unless ninja && File.basename(ninja) == "ninja" && File.executable?(ninja)
      raise "LLVM requires the configured Ninja executable"
    end

    pid = Process.fork do
      Process.setsid
      exec({ "HOMEBREW_CC_LOG_PATH" => log.to_s }, ninja, chdir: directory,
           out: log.to_s, err: [:child, :out])
    end
    status = wait_for_ninja(pid, remaining)
    interrupted = status.nil?
    status, forced = stop(pid) if interrupted
    return true if status.success?

    Kernel.system("/usr/bin/tail", "-n", "20", log.to_s)
    paused = interrupted &&
             (status.exitstatus == 130 || (forced && status.termsig == Signal.list["KILL"]))
    unless paused && File.foreach(log).none? { |line| line.start_with?("FAILED:") }
      raise "LLVM compilation failed (#{status})"
    end

    false
  end
end
