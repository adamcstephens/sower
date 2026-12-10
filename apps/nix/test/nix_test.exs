defmodule NixTest do
  use ExUnit.Case
  doctest Nix

  test "distinguishes store outputs and derivations without realizing either" do
    output = "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-example"
    drv = output <> ".drv"

    assert Nix.store_path?(output)
    refute Nix.store_derivation?(output)
    assert Nix.store_path?(drv)
    assert Nix.store_derivation?(drv)

    for invalid <- [nil, "example.drv", output <> "/nested.drv", "/nix/store/short-example.drv"] do
      refute Nix.store_path?(invalid)
      refute Nix.store_derivation?(invalid)
    end
  end
end
