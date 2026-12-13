defmodule SowerClient.Admin.Deploy do
  @moduledoc """
  `deploy` command payload for the garden admin socket.

  `seed_type` or `sid` scopes the deployment; an unscoped deploy checks pending
  work. By default the command observes terminal per-seed results for up to one
  hour. `wait: false` returns after enqueuing. The timeout ends observation
  only, never deployment work. `logs: true` streams best-effort per-seed output
  while waiting and cannot be combined with `wait: false`.
  """

  use SowerClient.Schema

  OpenApiSpex.schema(%{
    title: "AdminDeploy",
    type: :object,
    properties: %{
      seed_type: %Schema{
        type: :string,
        enum: SowerClient.Seed.seed_types(),
        nullable: true,
        description: "Scope the deployment to a seed type"
      },
      sid: %Schema{
        type: :string,
        nullable: true,
        description: "Scope the deployment to a single subscription sid"
      },
      force: %Schema{
        type: :boolean,
        default: false,
        description: "Force deployment even if identical to a previous success"
      },
      wait: %Schema{
        type: :boolean,
        default: true,
        description: "Wait for terminal results from every accepted seed"
      },
      logs: %Schema{
        type: :boolean,
        default: false,
        description: "Stream deployment output while waiting"
      },
      timeout: %Schema{
        type: :integer,
        minimum: 1,
        maximum: 86400,
        default: 3600,
        description: "Maximum observation time in seconds"
      }
    },
    required: []
  })
end
