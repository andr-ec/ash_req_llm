defmodule AshReqllm.Accounts do
  use Ash.Domain, otp_app: :ash_reqllm, extensions: [AshAdmin.Domain]

  admin do
    show?(true)
  end

  resources do
    resource AshReqllm.Accounts.Token
    resource AshReqllm.Accounts.User
  end
end
