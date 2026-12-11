defmodule Garden.Retention do
  @moduledoc """
  Prunes physical numbered generation links without collecting store paths.

  Managed and same-user profiles are pruned locally. Privileged requests name a
  system profile or a configured Home Manager account, never a caller-supplied path.
  The maintenance runner reports errors without interrupting other profiles.
  """

  def prune({:managed, profile}, count) do
    local(profile, count)
  end

  def prune(:nixos, count) do
    privileged("retain-nixos", nil, count)
  end

  def prune({:home_manager, username}, count) do
    if Garden.Config.get().systemd_scope == "user" do
      with {:ok, user} <- command("id", ["-un"]),
           true <- is_nil(username) or username == user,
           {:ok, state} <- owner_state_home(user) do
        local(Path.join(state, "nix/profiles/home-manager"), count)
      else
        false -> {:error, :home_manager_owner_mismatch}
        {:error, _} = error -> error
      end
    else
      if is_nil(username),
        do: {:error, :missing_home_manager_username},
        else: privileged("retain-home-manager", username, count)
    end
  end

  defp owner_state_home(user) do
    case System.get_env("XDG_STATE_HOME") do
      state when state in [nil, ""] ->
        with {:ok, entry} <- command("getent", ["--", "passwd", user]),
             [^user, _, _, _, _, "/" <> _ = home, _] <- String.split(entry, ":") do
          {:ok, Path.join(home, ".local/state")}
        else
          {:error, _} = error -> error
          _ -> {:error, :unknown_state_home}
        end

      "/" <> _ = state ->
        {:ok, state}

      _ ->
        {:error, :relative_state_home}
    end
  end

  defp privileged(type, user, count) do
    case SowerClient.Activator.retain(type, user, count, Garden.Config.get().activator_socket) do
      {:ok, _} -> :ok
      {:error, code, lines} -> {:error, {code, lines}}
      {:error, _} = error -> error
    end
  end

  defp local(profile, count) do
    case command("sower", ["retain-profile", profile, Integer.to_string(count)]) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp command(binary, args) do
    case System.cmd(binary, args, stderr_to_stdout: true) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, code} -> {:error, {binary, code, String.trim(output)}}
    end
  rescue
    error in ErlangError -> {:error, {binary, Exception.message(error)}}
  end
end
