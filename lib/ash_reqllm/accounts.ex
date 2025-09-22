defmodule AshReqllm.Accounts do
  use Ash.Domain, otp_app: :ash_reqllm, extensions: [AshAdmin.Domain, AshAi]

  admin do
    show?(true)
  end

  tools do
      tool :get_me, AshReqllm.Accounts.User, :get_me
    end


  resources do
    resource AshReqllm.Accounts.Token
    resource AshReqllm.Accounts.User
  end
end
