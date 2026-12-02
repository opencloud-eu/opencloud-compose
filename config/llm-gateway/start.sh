#!/bin/sh
# Start of the LLM gateway (ai/llm-gateway.yml): writes the LiteLLM configuration
# from the environment and starts the proxy.
#
# A target is offered only when it is configured:
#   mistral  MISTRAL_API_KEY is set
#   claude   ANTHROPIC_API_KEY is set
#   lokal    LLM_LOCAL_URL is set: a server in the own network, e.g. llama.cpp's
#            llama-server. LLM_LOCAL_API says how it is addressed:
#              anthropic (default)  Anthropic Messages API, URL without /v1
#                                   (http://host:8080); requests pass through as they are
#              openai               OpenAI chat completions, URL with /v1
#                                   (http://host:8080/v1)
# The clients see these three names only; GET /llm/v1/models lists the offered
# ones, in this order. The first one is the default of the typst-editor.
#
# The file holds no secrets: keys are referenced as os.environ/NAME.
#
# LLM_MISTRAL_URL and LLM_CLAUDE_URL replace the address of the provider; the
# tests of this script point them to a stand-in.
set -eu

config="${LLM_GATEWAY_CONFIG:-/tmp/llm-gateway.yaml}"

# LiteLLM refuses to start without a key. Say what to do instead of its long hint.
if [ -z "${LITELLM_MASTER_KEY:-}" ]; then
  echo "llm-gateway: LLM_GATEWAY_KEY is not set in .env. Create one with:  echo \"sk-\$(openssl rand -hex 32)\"" >&2
  exit 1
fi

# A YAML double-quoted string.
quote() {
  printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"
}

# model NAME UPSTREAM_MODEL KEY_VARIABLE [API_BASE]
model() {
  printf '  - model_name: %s\n    litellm_params:\n      model: %s\n' "$1" "$(quote "$2")"
  if [ -n "$3" ]; then printf '      api_key: os.environ/%s\n' "$3"; else printf '      api_key: "none"\n'; fi
  if [ -n "${4:-}" ]; then printf '      api_base: %s\n' "$(quote "$4")"; fi
  if [ -n "${LLM_RPM:-}" ]; then printf '      rpm: %s\n' "$((LLM_RPM + 0))"; fi
}

{
  echo "model_list:"
  offered=""
  if [ -n "${MISTRAL_API_KEY:-}" ]; then
    model mistral "mistral/${LLM_MISTRAL_MODEL:-mistral-large-4}" MISTRAL_API_KEY "${LLM_MISTRAL_URL:-}"
    offered="${offered} mistral"
  fi
  if [ -n "${ANTHROPIC_API_KEY:-}" ]; then
    model claude "anthropic/${LLM_CLAUDE_MODEL:-claude-opus-5-5}" ANTHROPIC_API_KEY "${LLM_CLAUDE_URL:-}"
    offered="${offered} claude"
  fi
  if [ -n "${LLM_LOCAL_URL:-}" ]; then
    key=""
    if [ -n "${LLM_LOCAL_API_KEY:-}" ]; then key=LLM_LOCAL_API_KEY; fi
    case "${LLM_LOCAL_API:-anthropic}" in
      openai) provider=hosted_vllm ;;
      *) provider=anthropic ;;
    esac
    model lokal "${provider}/${LLM_LOCAL_MODEL:-local}" "${key}" "${LLM_LOCAL_URL}"
    offered="${offered} lokal"
  fi
  if [ -z "${offered}" ]; then echo "  []"; fi
  cat <<'YAML'
litellm_settings:
  # Parameters a target does not know are left out instead of failing the request.
  drop_params: true
  # Never hand prompts or answers to logging callbacks.
  turn_off_message_logging: true
  request_timeout: 600
YAML
} > "${config}"

if [ -z "${offered}" ]; then
  echo "llm-gateway: no target configured (LLM_MISTRAL_API_KEY, LLM_ANTHROPIC_API_KEY or LLM_LOCAL_URL in .env); the gateway starts and offers nothing." >&2
else
  echo "llm-gateway: offering${offered}" >&2
fi

# The image's own entrypoint when there is one, the bare command otherwise.
if [ -x /app/docker-entrypoint.sh ]; then
  exec /app/docker-entrypoint.sh proxy --config "${config}" --host 0.0.0.0 --port "${LLM_GATEWAY_PORT:-4000}"
fi
exec litellm --config "${config}" --host 0.0.0.0 --port "${LLM_GATEWAY_PORT:-4000}"
