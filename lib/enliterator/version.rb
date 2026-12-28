module Enliterator
  # The engine's release. The gemspec reads it, `rake release` tags the commit
  # "v#{VERSION}", and a host may require it in its Gemfile
  # (`gem "enliterator", "~> 0.90.4", git: ..., tag: "v0.90.4"`), so Bundler refuses a
  # stale pin. Bump it in the commit that cuts a release; between releases it names
  # the last one cut. It is the only version there is: no separate RELEASE constant.
  VERSION = "0.90.4"
end
