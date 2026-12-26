# frozen_string_literal: true

module Ruact
  # Issue #143 — keeps the sources of the client out of `public/assets`.
  #
  # importmap-rails puts `app/javascript` in Propshaft's load path, so
  # `assets:precompile` copied every file there into `public/assets`, ruact's
  # `.jsx` components and the generated server-functions module included. A
  # browser cannot run them; the app serves what Vite builds from them. The
  # `.js` files an importmap serves are left alone.
  #
  # Propshaft has no setting that excludes files (`excluded_paths` removes whole
  # load paths), so this filters where it lists them. The method is private to
  # Propshaft: the spec drives a real `Propshaft::LoadPath` to catch a rename.
  module PropshaftSources
    EXTENSIONS = %w[.jsx .tsx .ts .mts .cts].freeze

    # @return [void] does nothing in an app without Propshaft
    def self.install!
      return unless defined?(::Propshaft::LoadPath)

      ::Propshaft::LoadPath.prepend(self)
    end

    private

    def without_dotfiles(files)
      javascript = "#{Rails.root.join('app/javascript')}/"

      super.reject do |file|
        # An app may add the load path relative (`assets.paths << "app/javascript"`).
        path = File.expand_path(file.to_s)
        path.start_with?(javascript) &&
          (path.start_with?("#{javascript}.ruact/") || EXTENSIONS.include?(File.extname(path).downcase))
      end
    end
  end
end
