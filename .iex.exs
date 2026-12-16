if Code.loaded?(Sower.Accounts.Organization) do
  Sower.Accounts.Organization.list()
  |> List.first()
  |> Map.get(:org_id)
  |> Sower.Repo.put_org_id()
else
  Application.ensure_all_started([:exsync])
end

import_if_available(SowerDev, only: [circus: 0])

IEx.configure(
  inspect: [
    pretty: true,
    limit: 1000,
    width: 80
  ],
  width: 80
)
