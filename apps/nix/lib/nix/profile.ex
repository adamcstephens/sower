defmodule Nix.Profile do
  @moduledoc """
  Reads Nix profile generation links. System profile adapters resolve the running
  configuration; managed profiles report each generation's immediate store target.
  """

  @doc "Path to the currently running version of the profile"
  @callback current_path() :: String.t()

  @doc "Calculate path to the profile"
  @callback profile_path() :: String.t()

  @doc "set tags"
  @callback tags() :: map()

  defmacro __using__(_opts) do
    caller = __CALLER__.module

    quote do
      use TypedStruct

      @derive Jason.Encoder

      typedstruct do
        field :current, Nix.Profile.Generation, enforce: true
        field :latest, Nix.Profile.Generation
        field :profiles, list(Nix.Profile.Generation), default: []
        field :tags, map(), default: %{}
      end

      @behaviour Nix.Profile
      import Nix.Profile

      @impl Nix.Profile
      def current_path() do
        profile_path()
      end

      @impl Nix.Profile
      def tags() do
        %{}
      end

      def get_state() do
        case profile() do
          {:ok, latest_generation} ->
            %unquote(caller){
              current: profile!(current_path()),
              latest: latest_generation,
              profiles: profiles(),
              tags: tags()
            }

          {:error, _} = err ->
            err
        end
      end

      def current_generation!() do
        current_path() |> profile!()
      end

      def profile(profile \\ profile_path()) do
        with {:ok, latest} <- follow_link(profile),
             {:ok, %File.Stat{ctime: ctime}} <- File.lstat(profile),
             {:ok, ctime} <- NaiveDateTime.from_erl(ctime),
             {:ok, ctime} <- DateTime.from_naive(ctime, "Etc/UTC") do
          {:ok,
           %Nix.Profile.Generation{
             created: ctime,
             path: latest,
             link: profile
           }}
        else
          {:error, _} = err -> err
        end
      end

      def profile!(profile \\ profile_path()) do
        {:ok, profile} = profile(profile)

        profile
      end

      def profiles(profile \\ profile_path()) do
        {:ok, generations} = Nix.Profile.generations(profile, &profile/1)
        generations
      end

      defoverridable(current_path: 0, tags: 0)
    end
  end

  def generations(path, read_generation \\ &read_store_generation/1) do
    parent = Path.dirname(path)
    pattern = ~r/\A#{Regex.escape(Path.basename(path))}-[0-9]+-link\z/

    with {:ok, files} <- File.ls(parent) do
      files
      |> Enum.filter(&Regex.match?(pattern, &1))
      |> Enum.sort()
      |> Enum.reduce_while({:ok, []}, fn file, {:ok, generations} ->
        case read_generation.(Path.expand(file, parent)) do
          {:ok, generation} -> {:cont, {:ok, [generation | generations]}}
          {:error, _} = error -> {:halt, error}
        end
      end)
    else
      {:error, _} = error -> error
    end
  end

  defp read_store_generation(link) do
    with {:ok, path} <- File.read_link(link),
         {:ok, stat} <- File.lstat(link, time: :posix) do
      {:ok,
       %Nix.Profile.Generation{path: path, link: link, created: DateTime.from_unix!(stat.mtime)}}
    else
      {:error, _} = error -> error
    end
  end

  def follow_link(path) do
    parent = Path.dirname(path)

    case File.read_link(path) do
      {:ok, source} ->
        source = Path.absname(source, parent)

        case source |> Path.absname() |> File.lstat() do
          {:ok, %{type: :symlink}} -> follow_link(source)
          {:ok, _} -> {:ok, source}
          {:error, _} = err -> err
        end

      {:error, _} = err ->
        err
    end
  end
end
