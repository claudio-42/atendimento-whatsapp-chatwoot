# frozen_string_literal: true

# PATCH - Estilo proprio (CSS) em todas as paginas do Chatwoot
#
# Coloca <link rel="stylesheet" href="/custom.css?v=..."> antes do </head> das paginas HTML.
# O CSS fica em chatwoot-patches/custom.css (montado em /app/public/custom.css).
# Para desfazer: remova as linhas deste patch e do CSS no compose.override.yaml e rode docker compose up -d.

class CustomStyleMiddleware
  CSS_PATH = Rails.root.join('public/custom.css')

  def initialize(app)
    @app = app
  end

  def call(env)
    status, headers, body = @app.call(env)
    return [status, headers, body] unless status == 200 && html?(headers) && File.exist?(CSS_PATH)

    html = +''
    body.each { |part| html << part }
    body.close if body.respond_to?(:close)
    return [status, headers, [html]] unless html.include?('</head>')

    tag = %(<link rel="stylesheet" href="/custom.css?v=#{File.mtime(CSS_PATH).to_i}">)
    html = html.sub('</head>', "#{tag}</head>")
    headers.delete('Content-Length')
    headers.delete('content-length')
    [status, headers, [html]]
  end

  private

  def html?(headers)
    type = headers['Content-Type'] || headers['content-type']
    type.to_s.include?('text/html')
  end
end

Rails.application.config.middleware.use(CustomStyleMiddleware)
