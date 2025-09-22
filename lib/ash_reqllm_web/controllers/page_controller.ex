defmodule AshReqllmWeb.PageController do
  use AshReqllmWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end
end
