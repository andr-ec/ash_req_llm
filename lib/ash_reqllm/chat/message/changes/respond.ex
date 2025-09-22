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
      # Pass empty list for tools to get all available tools
      ash_ai_opts = [
        otp_app: :ash_reqllm,
        tools: [],
        actor: context.actor,
        tenant: Map.get(context, :tenant),
        context: Map.new(Ash.Context.to_opts(context))
      ]
      
      # Get LangChain functions from AshAi and convert to ReqLLM tools
      langchain_tools = AshAi.functions(ash_ai_opts)
      reqllm_tools = LLMAdapter.convert_langchain_tools_to_reqllm(langchain_tools)

      # Stream the response and handle deltas
      {:ok, response} = ReqLLM.stream_text(
        "openai:gpt-4o",
        req_context,
        tools: reqllm_tools
      )

      # Process the stream
      response.stream
      |> Stream.each(fn chunk ->
        case chunk.type do
          :content when chunk.text not in [nil, ""] ->
            # Handle text delta
            AshReqllm.Chat.Message
            |> Ash.Changeset.for_create(
              :upsert_response,
              %{
                id: new_message_id,
                response_to_id: message.id,
                conversation_id: message.conversation_id,
                text: chunk.text
              },
              actor: %AshAi{}
            )
            |> Ash.create!()

          :tool_call ->
            # Tool calls will be handled at the end
            :ok

          _ ->
            :ok
        end
      end)
      |> Stream.run()

      # Get the assistant's response message from the response
      # The response.message contains the actual assistant response
      assistant_message = response.message
      
      # Create the final complete message
      if assistant_message do
        # Extract text from ContentPart list
        text_content = 
          assistant_message.content
          |> Enum.filter(&(&1.type == :text))
          |> Enum.map_join("", & &1.text)
        
        # Extract other fields from the ReqLLM.Message struct
        tool_calls = Map.get(assistant_message, :tool_calls)
        tool_results = Map.get(assistant_message, :tool_results)
        
        AshReqllm.Chat.Message
        |> Ash.Changeset.for_create(
          :upsert_response,
          %{
            id: new_message_id,
            response_to_id: message.id,
            conversation_id: message.conversation_id,
            complete: true,
            tool_calls: LLMAdapter.format_tool_calls(tool_calls),
            tool_results: LLMAdapter.format_tool_results(tool_results),
            text: text_content
          },
          actor: %AshAi{}
        )
        |> Ash.create!()
      end

      changeset
    end)
  end
end