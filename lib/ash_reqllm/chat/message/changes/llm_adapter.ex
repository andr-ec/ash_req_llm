defmodule AshReqllm.Chat.Message.Changes.LLMAdapter do
  @moduledoc """
  Adapter module to bridge between LangChain and ReqLLM APIs.
  Handles conversion of tools, messages, and responses between the two systems.
  """

  @doc """
  Converts LangChain Function tools to ReqLLM Tool format.
  """
  def convert_langchain_tools_to_reqllm(tools) when is_list(tools) do
    Enum.map(tools, fn %LangChain.Function{} = tool ->
      # LangChain functions are 2-arity (args, context)
      # ReqLLM expects 1-arity (args) or MFA format
      # Wrap the 2-arity function to make it 1-arity
      callback = wrap_langchain_callback(tool.function)
      
      # LangChain provides JSON Schema, but ReqLLM.Tool expects NimbleOptions format
      # Convert the JSON Schema to a simplified NimbleOptions schema
      parameter_schema = convert_json_schema_to_nimble_options(tool.parameters_schema)
      
      IO.inspect(tool.parameters_schema, label: "Original JSON Schema from LangChain")
      IO.inspect(parameter_schema, label: "Converted to NimbleOptions format")
      
      reqllm_tool = ReqLLM.Tool.new!(
        name: tool.name,
        description: tool.description,
        parameter_schema: parameter_schema,
        callback: callback
      )
      
      IO.inspect(reqllm_tool, label: "Created ReqLLM tool")
      reqllm_tool
    end)
  end

  def convert_langchain_tools_to_reqllm(_), do: []

  # Wrap a LangChain 2-arity callback to work with ReqLLM's 1-arity expectation
  defp wrap_langchain_callback(callback) when is_function(callback, 2) do
    # Create a 1-arity wrapper that calls the 2-arity function with empty context
    fn args ->
      # LangChain expects (args, context), we provide empty context
      callback.(args, %{})
    end
  end

  defp wrap_langchain_callback(callback) when is_function(callback, 1) do
    # Already 1-arity, use as-is
    callback
  end

  defp wrap_langchain_callback({module, function}) do
    # MFA format, keep as-is
    {module, function}
  end

  defp wrap_langchain_callback({module, function, args}) do
    # MFA with args, keep as-is
    {module, function, args}
  end

  @doc """
  Builds a ReqLLM context from a system prompt and message history.
  """
  def build_reqllm_context(system_prompt, messages) do
    ReqLLM.Context.new([
      ReqLLM.Context.system(system_prompt)
      | Enum.flat_map(messages, &convert_message_to_reqllm/1)
    ])
  end

  @doc """
  Converts a message from the database format to ReqLLM format.
  """
  def convert_message_to_reqllm(%{source: :agent} = message) do
    # Build assistant message with content
    assistant_parts = [ReqLLM.Context.assistant(message.text || "")]
    
    # Add tool results if present (they come after the assistant message)
    if message.tool_results && !Enum.empty?(message.tool_results) do
      tool_results_text = format_tool_results_for_context(message.tool_results)
      # In ReqLLM, tool results are typically sent as user messages
      assistant_parts ++ [ReqLLM.Context.user("Tool Results:\n#{tool_results_text}")]
    else
      assistant_parts
    end
  end

  def convert_message_to_reqllm(%{source: :user, text: text}) do
    [ReqLLM.Context.user(text)]
  end

  @doc """
  Formats tool calls for database storage.
  """
  def format_tool_calls(nil), do: nil
  def format_tool_calls(tool_calls) when is_list(tool_calls) do
    Enum.map(tool_calls, fn call ->
      # Handle both :id and :call_id keys, preferring :call_id for consistency
      call_id = Map.get(call, :call_id) || Map.get(call, :id)
      
      formatted = Map.take(call, [:status, :type, :name, :arguments, :index])
      
      if call_id do
        Map.put(formatted, :call_id, call_id)
      else
        formatted
      end
    end)
  end

  @doc """
  Formats tool results for database storage.
  """
  def format_tool_results(nil), do: nil
  def format_tool_results(tool_results) when is_list(tool_results) do
    Enum.map(tool_results, fn result ->
      Map.take(result, [:type, :tool_call_id, :name, :content, :display_text, :is_error, :options])
    end)
  end

  # Private functions

  defp convert_json_schema_to_nimble_options(nil), do: []
  defp convert_json_schema_to_nimble_options(json_schema) when is_map(json_schema) do
    # Convert JSON Schema properties to NimbleOptions format
    properties = Map.get(json_schema, "properties", %{})
    required = MapSet.new(Map.get(json_schema, "required", []))
    
    Enum.map(properties, fn {name, prop_schema} ->
      {String.to_atom(name), build_nimble_option(prop_schema, MapSet.member?(required, name))}
    end)
  end

  defp build_nimble_option(prop_schema, required?) do
    base_opts = [
      type: json_type_to_nimble_type(prop_schema["type"]),
      required: required?,
      doc: prop_schema["description"] || ""
    ]
    
    if prop_schema["default"] do
      Keyword.put(base_opts, :default, prop_schema["default"])
    else
      base_opts
    end
  end

  defp json_type_to_nimble_type("string"), do: :string
  defp json_type_to_nimble_type("number"), do: :float
  defp json_type_to_nimble_type("integer"), do: :integer
  defp json_type_to_nimble_type("boolean"), do: :boolean
  defp json_type_to_nimble_type("array"), do: {:list, :any}
  defp json_type_to_nimble_type("object"), do: :map
  defp json_type_to_nimble_type(_), do: :any

  defp format_tool_results_for_context(tool_results) do
    tool_results
    |> Enum.map(fn result ->
      "Tool: #{result["name"]}\nResult: #{result["content"]}"
    end)
    |> Enum.join("\n\n")
  end
end