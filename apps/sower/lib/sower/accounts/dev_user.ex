if Mix.env() in [:dev, :test] do
  defmodule Sower.Accounts.DevUser do
    @email "dev@localhost"

    def email, do: @email

    def find_or_create do
      Sower.Accounts.find_or_create_user(
        "00000000-0000-4000-8000-000000000000",
        %Ueberauth.Auth.Info{
          name: "Dev User",
          email: @email
        }
      )
    end
  end
end
