"""Skip a test when a core that its SoC manifests select needs a missing submodule.

CI's rtl group runs each test module that names this one, directly or through
another file in tests/. Import it in the tests that need it: a helper that
imports it adds every test module that uses the helper to that group.
"""
import unittest

from scripts.build.vendor import missing_for_socs
from tests.soc_inputs import soc_config


def require_socs(*configs):
    absent = missing_for_socs(configs)
    if absent:
        raise unittest.SkipTest('; '.join(absent))


def require_core(name):
    require_socs(soc_config(name))
