
opts = Plug.Session.init(store: :cookie, key: "_polianka_elixir", signing_salt: "pe-sess", same_site: "Lax", max_age: 3600)
conn = Plug.Test.conn(:get, "/") |> Map.put(:secret_key_base, PoliankaWeb.Endpoint.config(:secret_key_base))
conn = conn |> Plug.Session.call(opts) |> Plug.Conn.fetch_session() |> Plug.Conn.put_session(:user, "lili") |> Plug.Conn.send_resp(200, "")
IO.puts("COOKIE=" <> conn.resp_cookies["_polianka_elixir"].value)
