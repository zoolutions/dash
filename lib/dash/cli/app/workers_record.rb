# Writes the worker count `dash scale workers` leaves on a host for the next deploy. The
# containers already run that count, so a record that cannot be written only warns: it
# removes the record left before, so the next deploy sizes the host afresh, and says so
# when even that fails.
module Dash::Cli::App::WorkersRecord
  # The autoscaler's worker ladder back at the count a deploy computes: the record goes, so
  # the next deploy sizes the host afresh. One that cannot be removed only warns.
  def self.remove(sshkit, app, role:, host:)
    sshkit.execute(*app.remove_workers_record)
  rescue SSHKit::Command::Failed => e
    sshkit.warn "Could not remove the workers recorded for #{role} on #{host} (#{e.message.strip}), so the next deploy may boot that count"
  end

  def self.write(sshkit, app, role:, host:, count:)
    sshkit.execute(*app.write_workers_record(count))
  rescue SSHKit::Command::Failed => e
    failure = "Could not record #{count} workers for #{role} on #{host} (#{e.message.strip})"

    begin
      sshkit.execute(*app.remove_workers_record)
      sshkit.warn "#{failure}, so the next deploy sizes it afresh"
    rescue SSHKit::Command::Failed
      sshkit.warn "#{failure}, nor remove the count recorded before, so the next deploy may boot that one"
    end
  end
end
