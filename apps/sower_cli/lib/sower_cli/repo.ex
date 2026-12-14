defmodule SowerCli.Repo do
  @moduledoc """
  Collects publication provenance before evaluation. Remote flake evaluations
  use the locked reference from the same metadata that supplies their revision.
  """

  alias SowerCli.Output

  def prepare_source(%Nix.Eval.Request{} = request) do
    if request.type == :flake and not File.dir?(request.path) do
      case System.cmd("nix", ["flake", "metadata", "--json", "--", request.path]) do
        {json, 0} ->
          %{"url" => locked_url, "locked" => locked} = Jason.decode!(json)
          repo = flake_repo(locked)
          tags = [repo: repo, git_rev: locked["rev"]]
          {:ok, %{request | path: locked_url}, seed_tags(tags)}

        {_, status} ->
          Output.error("Cannot resolve flake source (nix exited #{status})")
          {:error, :flake_metadata_failed}
      end
    else
      {_, tags} =
        {request.path, []}
        |> get_eval_type_tags(request.type)
        |> get_jj_tags()
        |> get_git_tags()

      {:ok, request, seed_tags(tags)}
    end
  end

  defp flake_repo(%{"type" => forge, "owner" => owner, "repo" => repo} = locked)
       when forge in ["github", "gitlab", "sourcehut"] do
    if host = locked["host"], do: "#{host}/#{owner}/#{repo}", else: "#{forge}:#{owner}/#{repo}"
  end

  defp flake_repo(%{"url" => url}), do: repo_url(url)
  defp flake_repo(_locked), do: nil

  defp repo_url("git@" <> _ = scp_url), do: scp_url

  defp repo_url(url) do
    uri = URI.parse(url)

    if uri.host do
      URI.to_string(%{uri | userinfo: nil, query: nil, fragment: nil})
    end
  end

  defp seed_tags(pairs) do
    tags =
      for {key, value} <- pairs, not is_nil(value), uniq: true do
        %SowerClient.SeedTag{key: Atom.to_string(key), value: value}
      end

    Output.step("Discovered repository tags")

    tags
    |> Enum.map(&SowerClient.SeedTag.to_query_string/1)
    |> Enum.sort()
    |> Enum.map(&SowerCli.Output.info/1)

    tags
  end

  def find_dir(path) do
    if File.exists?(path) do
      path
    else
      nil
    end
  end

  def get_eval_type_tags({dir, existing}, :flake) do
    new =
      with true <- File.exists?("#{dir}/flake.lock"),
           nix when not is_nil(nix) <- System.find_executable("nix"),
           {metadata, 0} <- System.cmd(nix, ["flake", "metadata", "--json"], cd: dir) do
        Jason.decode!(metadata)
        |> Map.fetch!("locked")
        |> Enum.reduce([], fn
          {"dirtyRev", rev}, acc ->
            Keyword.put(acc, :flake_git_rev, rev) |> Keyword.put(:flake_dirty, "true")

          {"rev", rev}, acc ->
            Keyword.put(acc, :flake_git_rev, rev)

          _, acc ->
            acc
        end)
      else
        _ -> []
      end

    {dir, existing ++ new}
  end

  def get_eval_type_tags({path, existing}, :path) do
    dir = if File.dir?(path), do: path, else: Path.dirname(path)
    {dir, existing}
  end

  def get_jj_tags({dir, existing}) do
    new =
      case System.find_executable("jj") do
        nil ->
          []

        jj ->
          if is_jj?(jj, dir) do
            {change_id, 0} =
              System.cmd(
                jj,
                [
                  "log",
                  "-r",
                  "ancestors(@) & ~empty()",
                  "-n",
                  "1",
                  "--no-graph",
                  "-T",
                  "change_id"
                ],
                cd: dir
              )

            bookmarks =
              case System.cmd(
                     jj,
                     [
                       "log",
                       "-r",
                       "latest(ancestors(@) & ~empty()) & bookmarks()",
                       "--no-graph",
                       "-T",
                       ~s<"{ \\"local_bookmarks\\": [" ++ local_bookmarks.map(|b| "\\"" ++ b.name() ++ "\\"").join(", ") ++ "], \\"remote_bookmarks\\": [" ++ remote_bookmarks.map(|b| "\\"" ++ b.name() ++ "@" ++ b.remote() ++ "\\"").join(", ") ++ "]}">
                     ],
                     cd: dir
                   ) do
                {bookmarks, 0} when bookmarks != "" -> Jason.decode!(bookmarks)
                _ -> %{}
              end

            local_bookmarks =
              bookmarks
              |> Map.get("local_bookmarks", [])
              |> Enum.map(fn book -> {:jj_local_bookmark, book} end)

            remote_bookmarks =
              bookmarks
              |> Map.get("remote_bookmarks", [])
              |> Enum.reject(&String.ends_with?(&1, "@git"))
              |> Enum.map(fn book -> {:jj_bookmark, book} end)

            [jj_change_id: String.trim(change_id)] ++ local_bookmarks ++ remote_bookmarks
          else
            []
          end
      end

    {dir, existing ++ new}
  end

  def get_git_tags({dir, existing}) do
    new =
      case System.find_executable("git") do
        nil ->
          []

        git ->
          if is_git?(git, dir) do
            git_rev = git_rev(git, dir)

            repo =
              case System.cmd(git, ["remote", "get-url", "origin"],
                     cd: dir,
                     stderr_to_stdout: true
                   ) do
                {url, 0} -> repo_url(String.trim(url))
                _ -> nil
              end

            if git_dirty?(git, dir) do
              [repo: repo, git_dirty: "true", git_rev: git_rev && "#{git_rev}-dirty"]
            else
              [repo: repo, git_branch: git_branch(git, dir), git_rev: git_rev]
            end
            |> Enum.reject(fn {_, v} -> is_nil(v) end)
          else
            []
          end
      end

    {dir, existing ++ new}
  end

  defp git_rev(git, dir) do
    case System.cmd(git, ["rev-parse", "HEAD"], stderr_to_stdout: true, cd: dir) do
      {rev, 0} when rev != "HEAD" ->
        String.trim(rev)

      _ ->
        nil
    end
  end

  defp git_branch(git, dir) do
    case System.cmd(git, ["rev-parse", "--abbrev-ref", "HEAD"], stderr_to_stdout: true, cd: dir) do
      {branch, 0} -> String.trim(branch)
      _ -> nil
    end
  end

  defp git_dirty?(git, dir) do
    case System.cmd(git, ["status", "--porcelain"], stderr_to_stdout: true, cd: dir) do
      {"", 0} ->
        false

      {output, 0} ->
        Output.error("git status is dirty")
        IO.puts(output)
        true

      _ ->
        false
    end
  end

  defp is_git?(git, dir) do
    case System.cmd(git, ["rev-parse", "--git-dir"], stderr_to_stdout: true, cd: dir) do
      {_, 0} -> true
      _ -> false
    end
  end

  def is_jj?(jj, dir) do
    case System.cmd(jj, ["root"], stderr_to_stdout: true, cd: dir) do
      {_root, 0} ->
        true

      _ ->
        false
    end
  end
end
