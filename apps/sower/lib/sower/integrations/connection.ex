defmodule Sower.Integrations.Connection do
  @moduledoc """
  An organization's shared provider endpoint. The encrypted key is excluded
  from ordinary reads. Changing the endpoint requires supplying a key again.
  """

  use Sower.Schema

  import Ecto.Changeset
  import Ecto.Query

  @derive {Phoenix.Param, key: :sid}

  schema "integration_connections" do
    field :sid, SowerClient.Sid, autogenerate: true
    field :org_id, Ecto.UUID
    field :name, :string
    field :provider, Ecto.Enum, values: [:circus], default: :circus
    field :base_url, :string
    field :api_key, Fields.Encrypted, redact: true, load_in_query: false

    timestamps()
  end

  def current(%__MODULE__{} = connection) do
    from c in __MODULE__,
      where:
        c.id == ^connection.id and c.sid == ^connection.sid and c.base_url == ^connection.base_url
  end

  def changeset(%__MODULE__{} = connection, attrs) do
    changeset =
      connection
      |> cast(attrs, [:name, :base_url, :api_key])
      |> validate_required([:name, :base_url])
      |> validate_length(:name, max: 255)
      |> validate_change(:base_url, &validate_url/2)
      |> validate_format(:api_key, ~r/\A[!-~]+\z/)

    if is_nil(connection.id) or changed?(changeset, :base_url) do
      validate_required(changeset, :api_key)
    else
      changeset
    end
  end

  defp validate_url(field, url) do
    case URI.new(url) do
      {:ok, %URI{host: host, port: port, userinfo: nil, query: nil, fragment: nil} = uri}
      when host not in [nil, ""] and port in 1..65535 ->
        if uri.scheme == "https" or (uri.scheme == "http" and loopback_allowed?(host)) do
          []
        else
          [{field, "must use HTTPS"}]
        end

      _ ->
        [{field, "must be a valid base URL without credentials, query or fragment"}]
    end
  end

  defp loopback_allowed?(host) do
    Application.fetch_env!(:sower, :allow_loopback_http) and
      (host in ["localhost", "::1"] or
         match?({:ok, {127, _, _, _}}, :inet.parse_strict_address(String.to_charlist(host))))
  end
end
