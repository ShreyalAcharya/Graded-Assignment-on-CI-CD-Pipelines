"""Pytest configuration shared by the whole test suite.

The test database is configured HERE, before ``app.py`` is imported, because
Flask-PyMongo creates its client at import time. ``app.py`` calls
``load_dotenv()``, which never overrides variables that are already set, so a
real ``MONGO_URI`` in a developer's local ``.env`` can never be picked up (and
wiped) by the tests.

Override the test database with ``TEST_MONGO_URI`` (the CI pipeline points it
at a throwaway MongoDB service container).
"""
import os

os.environ["MONGO_URI"] = os.getenv(
    "TEST_MONGO_URI",
    "mongodb://localhost:27017/test_student_db?serverSelectionTimeoutMS=5000",
)
os.environ.setdefault("SECRET_KEY", "test-secret-key")
