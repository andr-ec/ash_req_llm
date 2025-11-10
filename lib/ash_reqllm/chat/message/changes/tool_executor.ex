defmodule AshReqllm.Chat.Message.Changes.ToolExecutor do
  @moduledoc """
  Handles tool execution for chat messages, including the agentic loop
  that executes tools and continues the conversation until completion.

  This module replicates the behavior of LangChain's `run(mode: :while_needs_response)`
  for ReqLLM-based conversations.
  """

  require Logger

  @max_iterations 5

  @doc """
  Executes the tool loop for a conversation.

  Takes accumulated data from a ReqLLM stream and executes any tool calls,
  then continues the conversation with the results until no more tools are needed.

  Returns {final_text, all_tool_calls, all_tool_results}
  """
  def execute_tool_loop(
        accumulated_data,
        req_context,
        langchain_tools,
        reqllm_tools,
        ash_ai_opts,
        message,
        message_id,
        model_string
      ) do
    if map_size(accumulated_data.tool_calls) > 0 do
      do_execute_loop(
        accumulated_data,
        req_context,
        langchain_tools,
        reqllm_tools,
        ash_ai_opts,
        message,
        message_id,
        model_string,
        1,
        [],
        []
      )
    else
      {accumulated_data.text, nil, nil}
    end
  end

  defp do_execute_loop(
         _data,
         _context,
         _lc_tools,
         _req_tools,
         _opts,
         _msg,
         _msg_id,
         _model_string,
         iteration,
         _all_calls,
         _all_results
       ) when iteration > @max_iterations do
    Logger.warning("Tool execution loop exceeded maximum iterations (#{@max_iterations})")
    {"Tool execution exceeded maximum iterations", nil, nil}
  end

  defp do_execute_loop(
         accumulated_data,
         context,
         langchain_tools,
         reqllm_tools,
         ash_ai_opts,
         message,
         message_id,
         model_string,
         iteration,
         previous_calls,
         previous_results
       ) do
    # Convert current tool calls to list format
    current_tool_calls = format_tool_calls(accumulated_data.tool_calls)

    Logger.info("Executing #{length(current_tool_calls)} tool calls (iteration #{iteration})")
    IO.inspect(current_tool_calls, label: "Tool calls to execute")

    # Execute the tools
    tool_results = execute_tools(current_tool_calls, langchain_tools, ash_ai_opts)
    IO.inspect(tool_results, label: "Tool execution results")

    # Update context with assistant's response and tool results
    # Build assistant message with tool calls using ReqLLM helpers
    tool_call_maps = current_tool_calls
    |> Enum.map(fn call ->
      %{
        id: call.call_id,
        name: call.name,
        arguments: call.arguments
      }
    end)

    assistant_message = ReqLLM.Context.assistant_with_tools(tool_call_maps, accumulated_data.text)
    context_with_assistant = ReqLLM.Context.append(context, assistant_message)

    # Add tool result messages using ReqLLM helpers
    updated_context = Enum.reduce(tool_results, context_with_assistant, fn result, ctx ->
      tool_result_msg = ReqLLM.Context.tool_result_message(
        result.name,
        result.tool_call_id,
        result.content
      )
      ReqLLM.Context.append(ctx, tool_result_msg)
    end)

    IO.puts("DEBUG: Messages in updated context for continuation:")
    Enum.each(updated_context.messages, fn msg ->
      IO.inspect(%{
        role: msg.role,
        content: msg.content,
        tool_calls: msg.tool_calls,
        tool_call_id: msg.tool_call_id
      }, label: "Message", limit: :infinity)
    end)

    # Continue conversation with updated context
    Logger.info("Continuing conversation after tool execution...")

    # Let's try without tools first to see if that's the issue
    IO.puts("DEBUG: Attempting continuation WITHOUT tools to test")
    case ReqLLM.stream_text(model_string, updated_context) do
      {:ok, response} ->
        IO.puts("DEBUG: Got response from continuation call")
        IO.inspect(response, label: "DEBUG: Continuation response", limit: :infinity)
        # Accumulate the new response
        new_accumulated = accumulate_stream(response.stream, message, message_id)
        IO.inspect(new_accumulated, label: "Final response after tool execution")

        # Accumulate all calls and results
        all_calls = previous_calls ++ current_tool_calls
        all_results = previous_results ++ tool_results

        # Check if more tools need to be called
        if map_size(new_accumulated.tool_calls) > 0 do
          # Recursively execute more tools
          do_execute_loop(
            new_accumulated,
            updated_context,
            langchain_tools,
            reqllm_tools,
            ash_ai_opts,
            message,
            message_id,
            model_string,
            iteration + 1,
            all_calls,
            all_results
          )
        else
          # No more tools to execute, return final results
          {new_accumulated.text, all_calls, all_results}
        end

      {:error, error} ->
        Logger.error("Failed to continue conversation: #{inspect(error)}")
        # Return what we have so far
        {accumulated_data.text, previous_calls ++ current_tool_calls, previous_results ++ tool_results}
    end
  end

  @doc """
  Accumulates streaming data from ReqLLM response.
  Updates the database with incremental text as it streams.
  """
  def accumulate_stream(stream, message, message_id) do
    Enum.reduce(stream, %{text: "", tool_calls: %{}, complete: false}, fn chunk, acc ->
      case chunk.type do
        :content when chunk.text not in [nil, ""] ->
          new_text = acc.text <> chunk.text

          # Update the message with incremental text (send only the NEW chunk)
          AshReqllm.Chat.Message
          |> Ash.Changeset.for_create(
            :upsert_response,
            %{
              id: message_id,
              response_to_id: message.id,
              conversation_id: message.conversation_id,
              text: chunk.text  # Send only the new chunk, not accumulated text
            },
            actor: %AshAi{}
          )
          |> Ash.create!()

          %{acc | text: new_text}

        :tool_call ->
          tool_id = Map.get(chunk.metadata, :id) || chunk.name

          updated_tool_calls =
            Map.update(acc.tool_calls, tool_id,
              %{
                name: chunk.name,
                arguments: chunk.arguments || %{},
                id: tool_id
              },
              fn existing ->
                %{existing |
                  arguments: Map.merge(existing.arguments || %{}, chunk.arguments || %{})}
              end
            )

          %{acc | tool_calls: updated_tool_calls}

        :meta ->
          if chunk.metadata[:finish_reason] do
            %{acc | complete: true}
          else
            acc
          end

        _ ->
          acc
      end
    end)
  end

  # Private helper functions

  defp format_tool_calls(tool_calls_map) do
    tool_calls_map
    |> Map.values()
    |> Enum.map(fn tool_call ->
      %{
        name: tool_call.name,
        arguments: tool_call.arguments,
        call_id: tool_call.id,
        type: "function",
        status: "complete"
      }
    end)
  end

  defp execute_tools(tool_calls, langchain_tools, ash_ai_opts) do
    tool_calls
    |> Enum.map(fn tool_call ->
      execute_single_tool(tool_call, langchain_tools, ash_ai_opts)
    end)
  end

  defp execute_single_tool(tool_call, langchain_tools, ash_ai_opts) do
    # Find the matching LangChain tool
    tool = Enum.find(langchain_tools, &(&1.name == tool_call.name))

    result = if tool do
      try do
        # Build context for LangChain function (expects args, context)
        context = build_tool_context(ash_ai_opts)

        # Execute the function
        format_tool_result(tool.function.(tool_call.arguments, context))
      rescue
        error ->
          Logger.error("Tool '#{tool_call.name}' execution failed: #{inspect(error)}")
          "Error executing tool: #{Exception.message(error)}"
      catch
        :exit, reason ->
          Logger.error("Tool '#{tool_call.name}' crashed: #{inspect(reason)}")
          "Tool execution crashed: #{inspect(reason)}"
      end
    else
      Logger.warning("Tool '#{tool_call.name}' not found in available tools")
      "Error: Tool '#{tool_call.name}' not found"
    end

    %{
      tool_call_id: tool_call.call_id,
      name: tool_call.name,
      content: result,
      type: "tool_result"
    }
  end

  defp build_tool_context(ash_ai_opts) do
    Map.merge(
      ash_ai_opts[:context] || %{},
      %{
        actor: ash_ai_opts[:actor],
        tenant: ash_ai_opts[:tenant],
        otp_app: ash_ai_opts[:otp_app]
      }
    )
  end

  defp format_tool_result({:ok, content}) when is_binary(content), do: content
  defp format_tool_result({:ok, content, _processed}), do: to_string(content)
  defp format_tool_result({:error, error}), do: "Error: #{error}"
  defp format_tool_result(content) when is_binary(content), do: content
  defp format_tool_result(other), do: inspect(other)

  # Determine which context builder to use based on model string
  defp get_context_builder(model_string) do
    cond do
      String.starts_with?(model_string, "anthropic:") ->
        AshReqllm.Chat.Message.Changes.ContextBuilders.Anthropic

      String.starts_with?(model_string, "openai:") ->
        AshReqllm.Chat.Message.Changes.ContextBuilders.OpenAI

      # Default to OpenAI format for other providers (most are OpenAI-compatible)
      true ->
        AshReqllm.Chat.Message.Changes.ContextBuilders.OpenAI
    end
  end

  # Legacy function - kept for reference but no longer used
  defp update_context_with_results(context, assistant_text, tool_results, tool_calls) do
    # Build the formatted tool_calls for the message
    formatted_tool_calls = tool_calls |> Enum.map(fn call ->
      %{
        id: call.call_id,
        type: "function",
        function: %{
          name: call.name,
          arguments: Jason.encode!(call.arguments)
        }
      }
    end)

    # Create assistant message with tool_calls
    # When there's no text content, we need to be careful about how it's encoded
    assistant_content = if assistant_text && assistant_text != "" do
      [ReqLLM.Message.ContentPart.text(assistant_text)]
    else
      # Empty content - will be handled by our custom encoding
      []
    end

    assistant_message = %ReqLLM.Message{
      role: :assistant,
      content: assistant_content,
      tool_calls: formatted_tool_calls,
      metadata: {}
    }

    # Add each tool result as a separate tool message (OpenAI format)
    tool_messages = tool_results
    |> Enum.map(fn result ->
      %ReqLLM.Message{
        role: :tool,
        tool_call_id: result.tool_call_id,
        content: [ReqLLM.Message.ContentPart.text(result.content)],
        metadata: %{name: result.name}
      }
    end)

    # Create new context with all messages
    new_context = ReqLLM.Context.new(context.messages ++ [assistant_message] ++ tool_messages)

    # Debug: inspect the messages to verify tool_calls are set
    IO.puts("DEBUG: Messages in new context:")
    Enum.each(new_context.messages, fn msg ->
      IO.inspect(%{
        role: msg.role,
        content: msg.content,
        tool_calls: msg.tool_calls,
        tool_call_id: msg.tool_call_id
      }, label: "Message")
    end)

    new_context
  end
end
