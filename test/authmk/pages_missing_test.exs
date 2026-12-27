defmodule Authmk.PagesMissingTest.Auth do
  use Authmk,
    otp_app: :authmk,
    repo: Authmk.Test.Repo,
    base_url: "http://localhost:4000",
    social_providers: [github: [client_id: "id", client_secret: "secret"]]
end

defmodule Authmk.PagesMissingTest do
  # authmk built without its pages (a Git dependency without bun). Points
  # authmk's app directory at an empty one: not async.
  use Authmk.EmulationCase, async: false

  @moduletag auth: Authmk.PagesMissingTest.Auth
  @moduletag :tmp_dir

  test "errors get a plain page, with the request's text escaped", %{
    browser: browser,
    tmp_dir: dir
  } do
    ebin = Path.join(dir, "authmk/ebin")
    File.mkdir_p!(ebin)
    Code.prepend_path(ebin)
    on_exit(fn -> Code.delete_path(ebin) end)
    assert Application.app_dir(:authmk) == Path.join(dir, "authmk")

    {_browser, conn} =
      get(browser, "/error", %{error: "access_denied", error_description: "<script>x</script>"})

    assert conn.status == 400
    assert ["text/html" <> _] = Plug.Conn.get_resp_header(conn, "content-type")
    assert conn.resp_body =~ "access_denied"
    refute conn.resp_body =~ "<script>x"
    refute conn.resp_body =~ "_app/"
  end
end
