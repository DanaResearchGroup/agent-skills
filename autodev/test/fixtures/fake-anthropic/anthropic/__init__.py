"""A fake `anthropic` package for the composer tests (I-1116).

A test copies this folder into its sandbox and puts it first on PYTHONPATH, so
the real composer runs end to end with no SDK, no key and no network. The fake
client writes two logs under $SB, and neither ever holds a key value:

- sdk.log: WHERE the key came from, as a label (file, env, env-auth-token).
- sdk-client.log: for each bound the composer must set (timeout, max_retries),
  whether the keyword was passed and equals the composer's own constant. The
  composer runs as __main__, so its constants are read from there.
"""
import os
import sys

FAKE_FILE_KEY = "sk-test-fake"
FAKE_ENV_KEY = "sk-test-env"
BOUNDS = (("timeout", "HTTP_TIMEOUT_SECONDS"), ("max_retries", "HTTP_MAX_RETRIES"))


class APIError(Exception):
    pass


class APIStatusError(APIError):
    status_code = 0


class AuthenticationError(APIStatusError):
    pass


class PermissionDeniedError(APIStatusError):
    pass


class NotFoundError(APIStatusError):
    pass


class BadRequestError(APIStatusError):
    pass


class RateLimitError(APIStatusError):
    pass


class APIConnectionError(APIError):
    pass


class _Block:
    type = "text"
    text = "Your fleet is done; collect and say what is next."


class _Usage:
    input_tokens = 10
    output_tokens = 5


class _Resp:
    content = [_Block()]
    usage = _Usage()


class _Messages:
    def create(self, **kwargs):
        return _Resp()


def _bound_label(kwargs, name, const):
    main = sys.modules.get("__main__")
    if name not in kwargs:
        return "missing"
    if not hasattr(main, const):
        return "no-constant"
    return "module-constant" if kwargs[name] == getattr(main, const) else "other-value"


class Anthropic:
    def __init__(self, api_key=None, **kwargs):
        # Compare, label, record the label. Never write a key value.
        env = os.environ
        if api_key is not None:
            src = "file" if api_key == FAKE_FILE_KEY else "arg-other"
        elif env.get("ANTHROPIC_API_KEY") == FAKE_ENV_KEY:
            src = "env"
        elif env.get("ANTHROPIC_AUTH_TOKEN") == FAKE_ENV_KEY:
            src = "env-auth-token"
        else:
            src = "none"
        with open(os.path.join(env["SB"], "sdk.log"), "a") as fh:
            fh.write("key_source=%s\n" % src)
        with open(os.path.join(env["SB"], "sdk-client.log"), "a") as fh:
            for name, const in BOUNDS:
                fh.write("%s=%s\n" % (name, _bound_label(kwargs, name, const)))
        self.messages = _Messages()
