"""Custom Checkov check (Python): no secrets passed as Dockerfile build arguments.

Build arguments are recorded in the image history (`docker history`) and in build
provenance, so a token passed with ARG leaks to anyone who can pull the image.
Use a BuildKit secret mount instead: RUN --mount=type=secret,id=api_token ...
"""
import re

from checkov.common.models.enums import CheckCategories, CheckResult
from checkov.dockerfile.base_dockerfile_check import BaseDockerfileCheck

SECRET_NAME = re.compile(r"(TOKEN|SECRET|PASSWORD|PASSWD|API_?KEY|PRIVATE_?KEY)", re.IGNORECASE)


class DockerfileSecretArg(BaseDockerfileCheck):
    def __init__(self) -> None:
        super().__init__(
            name="Do not pass secrets as build arguments; use a BuildKit secret mount",
            id="CKV_SHOP_2",
            categories=[CheckCategories.SECRETS],
            supported_instructions=["ARG"],
        )

    def scan_resource_conf(self, conf):
        for instruction in conf:
            value = instruction.get("value", "")
            name = value.split("=", 1)[0].strip()
            if SECRET_NAME.search(name):
                return CheckResult.FAILED, instruction
        return CheckResult.PASSED, None


check = DockerfileSecretArg()
