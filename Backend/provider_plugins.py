"""Bundled adapters. Lazy imports keep capability discovery free of IO and accounts."""

from __future__ import annotations


def _mini_probe(_provider, *, transport):
    return transport.doctor()


def _mini_quota(*, transport):
    import quota

    return quota._claude(transport)


def cli_probe(provider):
    import provider_cli

    return provider_cli.probe(provider)


def cli_run(*args):
    import provider_cli

    return provider_cli.run(*args)


def _codex():
    import mcp_inject
    import provider_cli as cli
    from provider_registry import CLIAdapter

    return CLIAdapter(
        account=cli._codex_account,
        command=cli._codex_command,
        models=cli._codex_models,
        rpc=cli._codex,
        injection=mcp_inject.CODEX,
        default_first=True,
    )


def _codex_quota():
    import quota

    return quota._codex()


def _agy():
    import mcp_inject
    import provider_cli as cli
    from provider_registry import CLIAdapter

    return CLIAdapter(
        account=cli._agy_account,
        command=cli._agy_command,
        prepare=cli._agy_model,
        injection=mcp_inject.AGY,
        combined_version=True,
        default_first=True,
        verify_images=True,
    )


def _agy_quota():
    import quota_agy

    return quota_agy.read()


def _grok():
    import mcp_inject
    import provider_cli as cli
    from provider_registry import CLIAdapter

    return CLIAdapter(
        account=cli._grok_account,
        command=cli._grok_command,
        injection=mcp_inject.GROK,
        reply_env="GROK_MAX_MCP_OUTPUT_BYTES",
    )


def _grok_quota():
    import quota_grok

    return quota_grok.read()


def _deepseek_probe(_provider, *, key):
    import deepseek

    return deepseek.probe(key)


def _deepseek_run(*args, key):
    import deepseek

    return deepseek.run(*args, key)


def _deepseek_quota(*, key):
    import deepseek

    return deepseek.balance(key)


def install():
    from provider_registry import CAPABILITIES_VERSION, EFFORTS, Provider, register

    shared = dict(tools=True, mcp=True, resume=True, steering=True, usage=True)
    cli = dict(transport="cli", probe=cli_probe, run=cli_run, **shared)
    register(Provider(
        id="claude",
        title="Claude Code",
        short="Claude",
        aliases=("Claude", "Claude Code", "克劳德"),
        transport="mini",
        probe=_mini_probe,
        images=True,
        efforts=("low", "medium", "high", "xhigh", "max"),
        read_quota=_mini_quota,
        quota_source="Claude Code",
        model_context=(("*[1m]", 131_072),),
        capabilities={
            "version": CAPABILITIES_VERSION,
            "instructions": "system",
            "ask": "queue",
            "internal_tools": "mcp",
            "task_channel": "structured",
            "attachments": "images",
            "resume": True,
            "steering": True,
        },
        **shared,
    ))
    register(Provider(
        id="codex",
        title="ChatGPT · Codex",
        short="ChatGPT",
        aliases=("ChatGPT", "Chat GPT", "GPT", "Codex", "OpenAI"),
        cli=_codex,
        images=True,
        efforts=EFFORTS,
        read_quota=_codex_quota,
        quota_source="本机 · Codex CLI",
        capabilities={
            "version": CAPABILITIES_VERSION,
            "instructions": "developer",
            "ask": "native",
            "internal_tools": "mcp",
            "task_channel": "structured",
            "attachments": "images",
            "resume": True,
            "steering": True,
        },
        **cli,
    ))
    register(Provider(
        id="agy",
        title="Google Antigravity",
        short="Antigravity",
        aliases=("Gemini", "Antigravity", "Google Antigravity", "AGY", "反重力", "双子座", "谷歌 Gemini"),
        cli=_agy,
        parse=lambda stream, event: stream._agy(event),
        images=True,
        efforts=("none", "low", "medium", "high", "xhigh", "max"),
        read_quota=_agy_quota,
        quota_source="本机 · Antigravity CLI",
        capabilities={
            "version": CAPABILITIES_VERSION,
            "instructions": "system",
            "ask": "queue",
            "internal_tools": "mcp",
            "task_channel": "structured",
            "attachments": "images",
            "resume": True,
            "steering": True,
        },
        **cli,
    ))
    register(Provider(
        id="grok",
        title="Grok Build",
        short="Grok",
        aliases=("Grok", "Grok Build", "xAI", "格罗克"),
        cli=_grok,
        parse=lambda stream, event: stream._grok(event),
        efforts=EFFORTS,
        read_quota=_grok_quota,
        quota_source="本机 · Grok Build",
        default_off=True,
        capabilities={
            "version": CAPABILITIES_VERSION,
            "instructions": "system",
            "ask": "queue",
            "internal_tools": "mcp",
            "task_channel": "structured",
            "attachments": "none",
            "resume": True,
            "steering": True,
        },
        **cli,
    ))
    register(Provider(
        id="deepseek",
        title="DeepSeek",
        short="DeepSeek",
        aliases=("DeepSeek", "Deep Seek", "深度求索", "DS"),
        transport="api",
        probe=_deepseek_probe,
        run=_deepseek_run,
        images=True,
        efforts=("none", "low", "high", "max"),
        read_quota=_deepseek_quota,
        quota_source="DeepSeek 官方 API",
        default_off=True,
        capabilities={
            "version": CAPABILITIES_VERSION,
            "instructions": "system",
            "ask": "queue",
            "internal_tools": "native",
            "task_channel": "structured",
            "attachments": "images",
            "resume": True,
            "steering": True,
        },
        **shared,
    ))
