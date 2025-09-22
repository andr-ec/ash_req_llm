defmodule AshReqllm.Chat.Message.Changes.Respond do
  use Ash.Resource.Change
  require Ash.Query
  
  alias AshReqllm.Chat.Message.Changes.LLMAdapter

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
      You are a helpful chat bot.
      Your job is to use the tools at your disposal to assist the user.
      """

      req_context = LLMAdapter.build_reqllm_context(system_prompt, messages)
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

      # Stream the response and handle deltas
      {:ok, response} = ReqLLM.stream_text(
        "openai:gpt-4o",
        req_context,
        tools: reqllm_tools
      )

      # Accumulate all streaming data
      accumulated_data = 
        response.stream
        |> Enum.reduce(
          %{text: "", tool_calls: %{}, last_upserted_text: "", complete: false},
          fn chunk, acc ->
            case chunk.type do
              :content when chunk.text not in [nil, ""] ->
                # Accumulate text
                new_text = acc.text <> chunk.text
                
                # Update the message with incremental text
                if new_text != acc.last_upserted_text do
                  AshReqllm.Chat.Message
                  |> Ash.Changeset.for_create(
                    :upsert_response,
                    %{
                      id: new_message_id,
                      response_to_id: message.id,
                      conversation_id: message.conversation_id,
                      text: new_text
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

      # Convert accumulated tool calls to list format
      tool_calls_list = 
        if map_size(accumulated_data.tool_calls) > 0 do
          accumulated_data.tool_calls
          |> Map.values()
          |> Enum.map(fn tool_call ->
            %{
              name: tool_call.name,
              arguments: tool_call.arguments,
              call_id: tool_call.id,  # Use call_id for consistency with database schema
              type: "function",
              status: "complete"
            }
          end)
        else
          nil
        end

      if tool_calls_list do
        IO.inspect(tool_calls_list, label: "Tool calls to save")
      end

      # Create the final complete message
      formatted_tool_calls = LLMAdapter.format_tool_calls(tool_calls_list)
      
      if formatted_tool_calls do
        IO.inspect(formatted_tool_calls, label: "Formatted tool calls")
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
          tool_results: nil,  # Tool results come from execution, not from the LLM
          text: accumulated_data.text
        },
        actor: %AshAi{}
      )
      |> Ash.create!()

      changeset
    end)
  end
end