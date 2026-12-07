# frozen_string_literal: true

# PATCH - Liberar a rede interna SO para o WAHA (Chatwoot 4.17+)
#
# A partir da 4.17 o Chatwoot usa o SafeFetch (protecao contra SSRF) para webhooks e downloads,
# e bloqueia enderecos de rede interna. O WAHA roda na rede interna do Docker (http://waha:3000),
# entao as mensagens do Chatwoot para o WhatsApp falhavam com:
#   "Hostname 'waha' has no public ip addresses"
#
# Este patch libera apenas os hosts da lista abaixo; todo o resto continua protegido.
# Montado em /app/config/initializers/zz_custom_waha_rede_interna.rb (chatwoot e chatwoot-worker).

module CustomSafeFetchAllowlist
  INTERNAL_HOSTS = %w[waha].freeze

  private

  def perform_request(&)
    host = URI.parse(options.url.to_s).host.to_s.downcase rescue ''
    return SafeFetch::PrivateNetworkRequest.new(options).perform(&) if INTERNAL_HOSTS.include?(host)

    super
  end
end

Rails.application.config.to_prepare do
  SafeFetch::Fetcher.prepend(CustomSafeFetchAllowlist)
  Rails.logger.info('[custom] Patch de rede interna do WAHA carregado')
end
