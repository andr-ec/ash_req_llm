defmodule AshReqllm.Chat.Message.Changes.Respond do
  use Ash.Resource.Change
  require Ash.Query

  alias AshReqllm.Chat.Message.Changes.{LLMAdapter, ToolExecutor}

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.before_transaction(changeset, fn changeset ->
      message = changeset.data

      messages =
        AshReqllm.Chat.Message
        |> Ash.Query.filter(conversation_id == ^message.conversation_id)
        |> Ash.Query.filter(id != ^message.id)
        |> Ash.Query.select([:text, :source, :tool_calls, :tool_results])
        |> Ash.Query.sort(inserted_at: :asc)
        |> Ash.read!()
        |> Enum.concat([%{source: :user, text: message.text}])

      system_prompt = """
      You are a helpful chat bot with access to tools.
      """

      req_context = LLMAdapter.build_reqllm_context(system_prompt, messages)
      IO.inspect(req_context, label: "Initial context being sent")
      new_message_id = Ash.UUID.generate()

      # Get tools from AshAi - using the public functions API
      # Don't pass tools key to get all available tools
      ash_ai_opts = [
        otp_app: :ash_reqllm,
        actor: context.actor,
        tenant: Map.get(context, :tenant),
        context: Map.new(Ash.Context.to_opts(context))
      ]

      # Get LangChain functions from AshAi and convert to ReqLLM tools
      langchain_tools = AshAi.functions(ash_ai_opts)
      IO.inspect(langchain_tools, label: "Available tools")
      reqllm_tools = LLMAdapter.convert_langchain_tools_to_reqllm(langchain_tools)
      IO.inspect(reqllm_tools, label: "ReqLLM tools")

      # Stream the response and handle deltas
      IO.inspect(reqllm_tools |> Enum.map(& &1.name), label: "Tool names available")
      model_string = "anthropic:claude-sonnet-4-20250514"
      {:ok, response} = ReqLLM.stream_text(
        model_string,
        req_context,
        tools: reqllm_tools
      )

      IO.inspect(response, label: "Response object", limit: :infinity)
      IO.inspect(response.stream, label: "Response stream", limit: :infinity)

      # Accumulate all streaming data
      IO.puts("DEBUG: About to enumerate initial response stream")
      accumulated_data =
        response.stream
        |> Enum.reduce(
          %{text: "", tool_calls: %{}, last_upserted_text: "", complete: false},
          fn chunk, acc ->
            IO.inspect(chunk, label: "Stream chunk", limit: :infinity)
            case chunk.type do
              :content when chunk.text not in [nil, ""] ->
                # Accumulate text
                new_text = acc.text <> chunk.text

                # Update the message with incremental text (send only the NEW chunk)
                if new_text != acc.last_upserted_text do
                  AshReqllm.Chat.Message
                  |> Ash.Changeset.for_create(
                    :upsert_response,
                    %{
                      id: new_message_id,
                      response_to_id: message.id,
                      conversation_id: message.conversation_id,
                      text: chunk.text  # Send only the new chunk, not accumulated text
                    },
                    actor: %AshAi{}
                  )
                  |> Ash.create!()
                end

                %{acc | text: new_text, last_upserted_text: new_text}

              :tool_call ->
                # Log and accumulate tool calls
                IO.inspect(chunk, label: "Tool call chunk")

                # Tool calls may come in fragments, accumulate by ID or name
                tool_id = Map.get(chunk.metadata, :id) || chunk.name

                updated_tool_calls =
                  Map.update(acc.tool_calls, tool_id,
                    %{
                      name: chunk.name,
                      arguments: chunk.arguments || %{},
                      id: tool_id
                    },
                    fn existing ->
                      # Merge arguments if this is a continuation
                      %{existing |
                        arguments: Map.merge(existing.arguments || %{}, chunk.arguments || %{})
                      }
                    end
                  )

                %{acc | tool_calls: updated_tool_calls}

              :meta ->
                # Check for finish reason
                IO.inspect(chunk, label: "Meta chunk")
                if chunk.metadata[:finish_reason] do
                  %{acc | complete: true}
                else
                  acc
                end

              _ ->
                # Log other chunk types for debugging
                IO.inspect(chunk, label: "Other chunk type")
                acc
            end
          end
        )

      IO.inspect(accumulated_data, label: "Accumulated data from stream")

      # Execute tool loop if tools were called
      {final_text, all_tool_calls, all_tool_results} =
        ToolExecutor.execute_tool_loop(
          accumulated_data,
          req_context,
          langchain_tools,
          reqllm_tools,
          ash_ai_opts,
          message,
          new_message_id,
          model_string
        )

      IO.inspect(final_text, label: "Final text to save")
      IO.inspect(all_tool_calls, label: "All tool calls")
      IO.inspect(all_tool_results, label: "All tool results")

      # Format for database storage
      formatted_tool_calls = LLMAdapter.format_tool_calls(all_tool_calls)
      formatted_tool_results = LLMAdapter.format_tool_results(all_tool_results)

      if formatted_tool_calls do
        IO.inspect(formatted_tool_calls, label: "Formatted tool calls")
      end

      if formatted_tool_results do
        IO.inspect(formatted_tool_results, label: "Formatted tool results")
      end

      AshReqllm.Chat.Message
      |> Ash.Changeset.for_create(
        :upsert_response,
        %{
          id: new_message_id,
          response_to_id: message.id,
          conversation_id: message.conversation_id,
          complete: true,
          tool_calls: formatted_tool_calls,
          tool_results: formatted_tool_results,
          text: final_text
        },
        actor: %AshAi{}
      )
      |> Ash.create!()

      changeset
    end)
  end
end
