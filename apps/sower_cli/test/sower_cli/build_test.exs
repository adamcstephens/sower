defmodule SowerCli.BuildTest do
  use ExUnit.Case, async: true

  alias SowerCli.Build

  @artifact "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-system"

  setup do
    dir = Path.join(System.tmp_dir!(), "sower-seed-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  @tag :nix
  @tag timeout: 120_000
  test "builds custom seed and ordinary jobs without metadata and prepares mixed registration" do
    fixture = Path.expand("../fixtures/seed-jobs.nix", __DIR__)

    {:ok, evaluations} = Nix.Eval.Jobs.run(fixture)
    {:ok, result} = Nix.Build.Jobs.run(evaluations.results)
    ordinary = Enum.find(result.results, &File.exists?(Path.join(&1.store_path, "ready")))
    wrapper = Enum.find(result.results, &File.exists?(Path.join(&1.store_path, "seed.json")))
    assert File.read!(Path.join(ordinary.store_path, "ready")) == "ready\n"
    repo_tag = %SowerClient.SeedTag{key: "revision", value: "abc"}
    assert [:skip, {:ok, seed}] = Build.seed_candidates(state([ordinary, wrapper]), [repo_tag])
    assert seed.name == "manifest-host"
    assert seed.seed_type == "nixos"
    assert seed.artifact == ordinary.store_path

    assert Enum.map(seed.tags, &{&1.key, &1.value}) ==
             [{"source", "cli"}, {"origin", "manifest"}, {"revision", "abc"}]
  end

  test "canonical wrappers register the manifest target and compose tags", %{dir: dir} do
    write_manifest(dir)
    repo_tag = %SowerClient.SeedTag{key: "revision", value: "abc"}

    for attr <- ["nixos/host", "home/host", "seed/service"] do
      assert [{:ok, seed}] = Build.seed_candidates(state([build(attr, dir)]), [repo_tag])
      assert seed.name == "host"
      assert seed.artifact == @artifact
      assert seed.artifact != dir
      assert seed.seed_type == "nixos"

      assert Enum.map(seed.tags, &{&1.key, &1.value}) ==
               [{"source", "cli"}, {"system", "x86_64-linux"}, {"revision", "abc"}]
    end
  end

  test "qualified canonical jobs are recognized", %{dir: dir} do
    write_manifest(dir)

    for attr <- [
          "packages.x86_64-linux.nixos/host",
          "packages.aarch64-linux.home/host",
          "legacyPackages.x86_64-linux.seed/service"
        ] do
      assert [{:ok, seed}] = Build.seed_candidates(state([build(attr, dir)]), [])
      assert seed.name == "host"
      assert seed.artifact == @artifact
    end
  end

  test "quoted canonical jobs register manifest identity, target and tags", %{dir: dir} do
    write_manifest(dir)
    repo_tag = %SowerClient.SeedTag{key: "revision", value: "abc"}

    for attr <- [
          ~s("nixos/host"),
          ~s("home/host.example"),
          ~s("seed/service.example"),
          ~s(packages.x86_64-linux."nixos/host.example"),
          ~s(packages.aarch64-linux."home/host.example"),
          ~s(legacyPackages.x86_64-linux."seed/service.example"),
          ~s("packages"."x86_64-linux"."nixos/host.example"),
          ~s("legacyPackages"."aarch64-linux"."seed/service.example"),
          ~s("packages.with.dot"."x86_64-linux"."home/user.example"),
          ~S(packages.x86_64-linux."seed/service\".example")
        ] do
      assert [{:ok, seed}] = Build.seed_candidates(state([build(attr, dir)]), [repo_tag])
      assert seed.name == "host"
      assert seed.seed_type == "nixos"
      assert seed.artifact == @artifact
      assert seed.artifact != dir

      assert Enum.map(seed.tags, &{&1.key, &1.value}) ==
               [{"source", "cli"}, {"system", "x86_64-linux"}, {"revision", "abc"}]
    end
  end

  test "unquoted dotted canonical jobs retain manifest registration", %{dir: dir} do
    write_manifest(dir)

    for attr <- [
          "nixos/host.example",
          "home/host.example",
          "seed/service.example",
          "packages.x86_64-linux.nixos/host.example",
          "packages.aarch64-linux.home/host.example",
          "legacyPackages.x86_64-linux.seed/service.example"
        ] do
      assert [{:ok, seed}] = Build.seed_candidates(state([build(attr, dir)]), [])
      assert seed.name == "host"
      assert seed.artifact == @artifact
    end
  end

  @tag :nix
  test "flake publication pins the evaluated repository, not the CLI checkout", %{dir: dir} do
    File.write!(Path.join(dir, "flake.nix"), "{ outputs = { self }: { revision = self.rev; }; }")
    {_, 0} = System.cmd("git", ["init", "--quiet"], cd: dir)
    {_, 0} = System.cmd("git", ["add", "flake.nix"], cd: dir)

    {_, 0} =
      System.cmd(
        "git",
        [
          "-c",
          "user.name=test",
          "-c",
          "user.email=test@example.org",
          "commit",
          "--quiet",
          "--no-gpg-sign",
          "--message",
          "fixture"
        ],
        cd: dir
      )

    {rev, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: dir)
    revision = String.trim(rev)
    request = Nix.Eval.Request.parse("git+file://#{dir}#revision")

    ExUnit.CaptureIO.capture_io(fn ->
      assert {:ok, locked, tags} = SowerCli.Repo.prepare_source(request)

      assert Map.new(tags, &{&1.key, &1.value}) == %{
               "repo" => "file://#{dir}",
               "git_rev" => revision
             }

      assert locked.path =~ revision

      assert {^revision, 0} =
               System.cmd("nix", ["eval", "--raw", Nix.Eval.Request.to_flake_uri(locked)])
    end)
  end

  test "only explicitly selected flake packages publish without a manifest" do
    attr = ~s(packages.aarch64-linux."tool.v2")
    request = %Nix.Eval.Request{type: :flake, attr: attr}
    eval = %Nix.Eval{request: request, output: %{"system" => "aarch64-linux"}}
    build = %Nix.Build{eval: eval, store_path: @artifact, status: :ok}
    state = %{state([build]) | request: request}
    repo_tags = [%SowerClient.SeedTag{key: "git_rev", value: "abc"}]

    assert [{:ok, seed}] = Build.seed_candidates(state, repo_tags)
    assert {seed.name, seed.seed_type, seed.artifact} == {"tool.v2", "package", @artifact}

    assert Map.new(seed.tags, &{&1.key, &1.value}) == %{
             "attr" => attr,
             "source" => "cli",
             "git_rev" => "abc",
             "system" => "aarch64-linux"
           }

    for unselected <- [%{request | attr: "packages.aarch64-linux"}, %{request | type: :path}] do
      assert [:skip] = Build.seed_candidates(%{state | request: unselected}, [])
    end
  end

  test "ordinary jobs and obsolete namespaces do not register", %{dir: dir} do
    write_manifest(dir)

    for attr <- [
          nil,
          "package/tool",
          "custom/service",
          "manifest/nixos/host",
          "packages.x86_64-linux.manifest/home/host",
          "packages.x86_64-linux.notseed/service",
          "packages.x86_64-linux.package/nixos/host",
          ~s("package/nixos/host"),
          ~s("manifest/nixos/host"),
          ~s(packages.x86_64-linux."package/nixos/host"),
          ~s(packages.x86_64-linux."notseed/service"),
          ~s(packages.x86_64-linux."nixos/"),
          ~s(packages.x86_64-linux."nixos/host".outPath),
          ~s(packages.x86_64-linux."nixos/host)
        ] do
      assert [:skip] = Build.seed_candidates(state([build(attr, dir)]), [])
    end
  end

  test "invalid canonical manifest is a registration error", %{dir: dir} do
    File.write!(Path.join(dir, "seed.json"), "not json")

    assert [{:error, {:manifest_failed, _}}] =
             Build.seed_candidates(state([build("nixos/host", dir)]), [])
  end

  test "missing and unsupported canonical manifests report registration errors", %{dir: dir} do
    assert [{:error, {:manifest_failed, :enoent}}] =
             Build.seed_candidates(state([build("home/host", dir)]), [])

    write_manifest(dir, 2)

    assert [{:error, {:manifest_failed, _}}] =
             Build.seed_candidates(state([build("seed/service", dir)]), [])
  end

  test "registration errors and malformed manifests are retained", %{dir: dir} do
    write_manifest(dir)
    client = Req.new(base_url: "http://127.0.0.1:0", retry: false)
    state = %{state([build("nixos/host", dir)]) | flags: %{non_authoritative: false}}
    SowerCli.Output.init(debug: true)

    ExUnit.CaptureIO.capture_io(fn ->
      assert [{:error, %Req.TransportError{reason: :econnrefused}}] =
               Build.register_seeds(state, client, [])

      File.write!(Path.join(dir, "seed.json"), "{}")
      assert [{:error, {:manifest_failed, _}}] = Build.register_seeds(state, client, [])
    end)
  end

  defp write_manifest(dir, version \\ 1) do
    File.write!(
      Path.join(dir, "seed.json"),
      Jason.encode!(%{
        version: version,
        name: "host",
        seed_type: "nixos",
        artifact: @artifact,
        tags: %{system: "x86_64-linux"}
      })
    )
  end

  defp state(builds) do
    %Build{builds: builds, options: %{tag: ["source=cli"]}}
  end

  defp build(attr, path) do
    %Nix.Build{
      store_path: path,
      status: :ok,
      eval: %Nix.Eval{request: %Nix.Eval.Request{attr: attr}}
    }
  end
end
