"""The Terraform tests must run on the defaults in variables.tf, not on a local terraform.tfvars."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]


class DefaultsTests(unittest.TestCase):
    def setUp(self):
        blocks = re.findall(r'^variable "(\w+)" \{\n(.*?)^\}', (ROOT / "variables.tf").read_text(), re.M | re.S)
        self.inputs = dict(blocks)
        tests = (ROOT / "tests/plan.tftest.hcl").read_text()
        top = re.search(r"^variables \{\n(.*?)^\}", tests, re.M | re.S).group(1)
        self.reset = set(re.findall(r"^  (\w+)\s*= null$", top, re.M))

    def test_every_input_is_reset_to_its_default(self):
        self.assertEqual(self.reset, set(self.inputs))

    def test_null_means_the_default(self):
        # Terraform turns null into the default only for nullable = false. For the others the default
        # must itself be null, or the Terraform tests would not see it.
        for name, body in self.inputs.items():
            with self.subTest(name):
                self.assertRegex(body, r"(?m)^  (nullable\s*= false|default\s*= null)$")
