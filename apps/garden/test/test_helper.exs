ExUnit.start()

# Socket integration tests start these children with their own configuration.
:ok = Supervisor.terminate_child(Garden.Supervisor, Garden.Socket)
:ok = Supervisor.terminate_child(Garden.Supervisor, Garden.Scheduler)
Logger.delete_module_level(Garden.Socket)

ExUnit.after_suite(fn _results ->
  state_dir = Garden.Config.get().state_directory

  if String.starts_with?(state_dir, System.tmp_dir!()) do
    File.rm_rf!(state_dir)
  end
end)
