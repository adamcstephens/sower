defmodule SowerClient.Admin.Reply do
  @moduledoc """
  Reply frame for the garden admin socket (garden -> CLI).

  `ok` frames carry data, status reports, or tagged deployment progress;
  `error` frames carry a human-readable reason. A terminal `complete` frame
  carries the CLI exit code.
  """

  use SowerClient.Schema

  OpenApiSpex.schema(%{
    title: "AdminReply",
    type: :object,
    properties: %{
      v: %Schema{
        type: :integer,
        default: 1,
        description: "Protocol version"
      },
      id: %Schema{
        type: :string,
        description: "Request id this frame replies to"
      },
      kind: %Schema{
        type: :string,
        enum: ["ok", "error", "complete"],
        description: "Frame type"
      },
      data: %Schema{
        type: :string,
        nullable: true,
        description: "Human-readable message"
      },
      exit_code: %Schema{
        type: :integer,
        nullable: true,
        description: "Exit code, present on the terminal complete frame"
      },
      progress: %Schema{
        type: :object,
        description:
          "Tagged deployment event: checking, queued, started, log, succeeded, failed or current"
      },
      status: SowerClient.Admin.StatusReport
    },
    required: [:id, :kind]
  })
end
