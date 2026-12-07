# frozen_string_literal: true

# PATCH - Visibilidade e atribuicao de conversas (Chatwoot 4.12.1)
#
# Regras:
#   - Administradores veem e fazem tudo (como antes).
#   - Agentes veem apenas conversas SEM atendente ou atribuidas a ELES MESMOS
#     (alem de precisarem ser membros da caixa de entrada, como ja era).
#   - Como so quem enxerga a conversa pode mexer nela, uma conversa ja atribuida
#     so pode ser transferida pelo atendente atual ou por um administrador.
#     Conversa sem atendente pode ser pega/atribuida por qualquer agente.
#
# Cobre: lista e contadores, filtros avancados, busca, abrir conversa (e tudo
# dentro dela: mensagens, atribuicao, status, etiquetas...), conversas do contato,
# acoes em massa, atualizacao em tempo real (websocket) e notificacoes.
#
# Montado em /app/config/initializers/zz_custom_visibilidade.rb (chatwoot e chatwoot-worker).
# Para desfazer: remova a linha do volume no compose.override.yaml e rode: docker compose up -d
# Ao atualizar o Chatwoot: confira se as classes abaixo ainda existem e teste de novo.

module CustomVisibility
  THREAD_KEY = :custom_cable_conversation

  module_function

  def admin?(user, account)
    return false if user.nil? || account.nil?

    AccountUser.find_by(account_id: account.id, user_id: user.id)&.administrator? || false
  end

  # Somente usuarios humanos (User) sao restringidos; bots/integracoes seguem como antes.
  def restricted?(user, account)
    user.is_a?(User) && !admin?(user, account)
  end

  def can_view?(user, conversation)
    return true unless restricted?(user, conversation.account)

    conversation.assignee_id.nil? || conversation.assignee_id == user.id
  end

  def scope(relation, user)
    relation.where('conversations.assignee_id IS NULL OR conversations.assignee_id = ?', user.id)
  end

  def with_conversation(conversation)
    previous = Thread.current[THREAD_KEY]
    Thread.current[THREAD_KEY] = conversation
    yield
  ensure
    Thread.current[THREAD_KEY] = previous
  end

  def current_conversation
    Thread.current[THREAD_KEY]
  end
end

# 1) Lista, contadores, filtros avancados e conversas do contato
module CustomPermissionFilterPatch
  def perform
    result = super
    return result unless CustomVisibility.restricted?(user, account)

    CustomVisibility.scope(result, user)
  end
end

# 1b) O filtro "participando" do ConversationFinder troca a consulta inteira; reaplica a regra.
module CustomConversationFinderPatch
  private

  def find_all_conversations
    result = super
    return result unless CustomVisibility.restricted?(current_user, current_account)

    @conversations = CustomVisibility.scope(@conversations, current_user)
  end
end

# 2) Abrir a conversa e tudo dentro dela (mensagens, atribuir, resolver, etiquetas...)
module CustomConversationPolicyPatch
  def show?
    return false unless super
    return true unless user.is_a?(User)
    return true if administrator?

    record.assignee_id.nil? || record.assignee_id == user.id
  end
end

# 3) Busca (conversas e mensagens)
module CustomSearchServicePatch
  private

  def filter_conversations
    result = super
    return result unless CustomVisibility.restricted?(current_user, current_account)

    @conversations = CustomVisibility.scope(result, current_user)
  end

  def filter_messages
    result = super
    return result unless CustomVisibility.restricted?(current_user, current_account)
    return Message.none unless result.respond_to?(:where)

    visible = CustomVisibility.scope(current_account.conversations, current_user).select(:id)
    @messages = result.where(conversation_id: visible)
  end
end

# 4) Acoes em massa: o agente so altera conversas que ele pode ver, nas caixas de entrada dele
module CustomBulkActionsJobPatch
  def records_to_updated(ids)
    result = super
    return result if result.nil?

    user = Current.user
    return result unless CustomVisibility.restricted?(user, @account)

    inbox_ids = user.inboxes.where(account_id: @account.id).select(:id)
    CustomVisibility.scope(result, user).where(inbox_id: inbox_ids)
  end
end

# 5) Tempo real: eventos de conversa/mensagem atribuida vao so para o atendente + administradores.
#    "assignee_changed" continua indo para todos, para a conversa sumir da lista "Nao atribuidas".
module CustomActionCablePatch
  CONVERSATION_EVENTS = %i[
    conversation_created conversation_read conversation_status_changed conversation_updated
    conversation_typing_on conversation_typing_off team_changed conversation_contact_changed
  ].freeze
  MESSAGE_EVENTS = %i[message_created message_updated first_reply_created].freeze

  CONVERSATION_EVENTS.each do |name|
    define_method(name) do |event|
      CustomVisibility.with_conversation(event.data[:conversation]) { super(event) }
    end
  end

  MESSAGE_EVENTS.each do |name|
    define_method(name) do |event|
      CustomVisibility.with_conversation(event.data[:message]&.conversation) { super(event) }
    end
  end

  def conversation_mentioned(event)
    return unless CustomVisibility.can_view?(event.data[:user], event.data[:conversation])

    super
  end

  private

  def user_tokens(account, agents)
    conversation = CustomVisibility.current_conversation
    return super if conversation.nil? || conversation.assignee_id.nil?

    # Administradores sao adicionados pelo metodo original.
    super(account, agents.where(id: conversation.assignee_id))
  end
end

# 6) Notificacoes: ninguem recebe aviso (com previa da mensagem) de conversa que nao pode ver
module CustomNotificationBuilderPatch
  def perform
    if primary_actor.is_a?(Conversation) && !CustomVisibility.can_view?(user, primary_actor)
      return nil
    end

    super
  end
end

Rails.application.config.to_prepare do
  Conversations::PermissionFilterService.prepend(CustomPermissionFilterPatch)
  ConversationFinder.prepend(CustomConversationFinderPatch)
  ConversationPolicy.prepend(CustomConversationPolicyPatch)
  SearchService.prepend(CustomSearchServicePatch)
  BulkActionsJob.prepend(CustomBulkActionsJobPatch)
  ActionCableListener.prepend(CustomActionCablePatch)
  NotificationBuilder.prepend(CustomNotificationBuilderPatch)
  Rails.logger.info('[custom] Patch de visibilidade de conversas carregado')
end
