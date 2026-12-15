# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.McpServer.Handler do
  @moduledoc """
  The `ExMCP.Server.Handler` that `Elzoo.McpServer.Plug` gives `ExMCP.HttpPlug`.
  ex_mcp starts one handler process per request; its `init/1` receives the
  server and the request's verified principal, so every callback decides on
  the current request's principal only.
  """
  use ExMCP.Server.Handler

  alias Elzoo.McpServer

  @supported_protocol_versions ~w(2025-11-25 2025-06-18 2025-03-26 2024-11-05)
  @default_protocol_version "2025-11-25"

  @doc false
  def supported_protocol_versions, do: @supported_protocol_versions

  @impl true
  def init({%McpServer{} = server, %Elzoo.Principal{} = principal}),
    do: {:ok, %{server: server, principal: principal}}

  @impl true
  def handle_initialize(params, state) when is_map(params) do
    case negotiate_protocol_version(params) do
      {:ok, version} ->
        {:ok,
         %{
           protocolVersion: version,
           serverInfo: %{name: "elzoo-mcp-server", version: "1"},
           capabilities: %{tools: %{}}
         }, state}

      {:error, :invalid_protocol_version} ->
        {:error, ExMCP.Error.protocol_error(-32_602, "invalid_protocol_version"), state}
    end
  end

  def handle_initialize(_params, state),
    do: {:error, ExMCP.Error.protocol_error(-32_602, "invalid_protocol_version"), state}

  defp negotiate_protocol_version(params) do
    case Map.fetch(params, "protocolVersion") do
      :error ->
        {:ok, preferred_protocol_version()}

      {:ok, version} when version in @supported_protocol_versions ->
        {:ok, version}

      {:ok, version} when is_binary(version) ->
        {:ok, preferred_protocol_version()}

      {:ok, _malformed} ->
        {:error, :invalid_protocol_version}
    end
  end

  defp preferred_protocol_version do
    case ExMCP.Internal.VersionRegistry.preferred_version() do
      version when version in @supported_protocol_versions -> version
      _ -> @default_protocol_version
    end
  end

  @impl true
  def handle_list_tools(_cursor, state),
    do: {:ok, McpServer.list_tools(state.server, state.principal), nil, state}

  @impl true
  def handle_call_tool(name, arguments, state) do
    case McpServer.call_tool(state.server, state.principal, name, arguments) do
      {:ok, text} -> {:ok, %{content: [%{type: "text", text: text}]}, state}
      {:tool_error, text} -> {:ok, %{content: [%{type: "text", text: text}], isError: true}, state}
      {:error, reason} -> {:error, reason, state}
    end
  end
end
