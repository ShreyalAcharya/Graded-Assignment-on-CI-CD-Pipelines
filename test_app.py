from types import SimpleNamespace

import pytest
from bson.objectid import ObjectId
from pymongo.errors import ServerSelectionTimeoutError

# conftest.py points MONGO_URI at a throwaway test database before this import
from app import app, mongo

SEED_ID = "66fddff25f4b5f6a0a123456"


@pytest.fixture
def client():
    app.config["TESTING"] = True
    client = app.test_client()

    # Setup: clear and create test data
    with app.app_context():
        mongo.db.students.delete_many({})
        mongo.db.students.insert_one({
            "_id": ObjectId(SEED_ID),
            "name": "Test Student",
            "email": "test@student.com",
            "course": "Flask"
        })
    yield client

    # Teardown: drop the test DB after each test
    with app.app_context():
        mongo.cx.drop_database(mongo.db.name)


# ---------------------------------------------------------------------------
# Core routes - success cases
# ---------------------------------------------------------------------------

def test_home_page(client):
    """Test if home page loads correctly"""
    response = client.get('/')
    assert response.status_code == 200
    # DEMO: intentionally broken assertion to show the pipeline stopping at the Test stage
    assert b"Student Registration Portal" in response.data


def test_add_student(client):
    """Test adding a new student"""
    data = {"name": "New User", "email": "new@user.com", "course": "Python"}
    response = client.post('/add', data=data, follow_redirects=True)
    assert response.status_code == 200
    assert b"New User" in response.data


def test_add_student_form_page(client):
    """GET /add renders the empty form"""
    response = client.get('/add')
    assert response.status_code == 200
    assert b"name" in response.data


def test_update_student(client):
    """Test updating a student"""
    data = {"name": "Updated Name", "email": "updated@student.com", "course": "Updated Course"}
    response = client.post(f'/update/{SEED_ID}', data=data, follow_redirects=True)
    assert response.status_code == 200
    assert b"Updated Name" in response.data


def test_delete_student(client):
    """Test deleting a student"""
    # Add a temporary student
    with app.app_context():
        student_id = mongo.db.students.insert_one({
            "name": "Temp User",
            "email": "temp@user.com",
            "course": "Temp Course"
        }).inserted_id

    response = client.get(f'/delete/{student_id}', follow_redirects=True)
    assert response.status_code == 200
    assert b"Temp User" not in response.data


def test_health_ok(client, monkeypatch):
    """/health returns 200 + the image version when MongoDB is reachable"""
    monkeypatch.setenv("APP_VERSION", "abc123")
    response = client.get('/health')
    assert response.status_code == 200
    assert response.get_json() == {"status": "ok", "mongo": "up", "version": "abc123"}


# ---------------------------------------------------------------------------
# Core routes - failure cases
# ---------------------------------------------------------------------------

def test_health_reports_db_down(client, monkeypatch):
    """/health must return 503 (and fail the deploy gate) when MongoDB is unreachable"""
    def broken_ping(*args, **kwargs):
        raise ServerSelectionTimeoutError("no MongoDB available")

    # Replace the whole client for this test (pymongo builds a new Database
    # object on every `.admin` access, so patching that object would not stick)
    monkeypatch.setattr(mongo, "cx", SimpleNamespace(admin=SimpleNamespace(command=broken_ping)))
    response = client.get('/health')
    assert response.status_code == 503
    body = response.get_json()
    assert body["status"] == "error"
    assert body["mongo"] == "down"


def test_unknown_route_returns_404(client):
    response = client.get('/this-page-does-not-exist')
    assert response.status_code == 404


def test_add_student_missing_fields_is_rejected(client):
    """A POST without the required form fields is a 400 and nothing is stored"""
    response = client.post('/add', data={"name": "No Email"})
    assert response.status_code == 400
    with app.app_context():
        assert mongo.db.students.count_documents({"name": "No Email"}) == 0


def test_update_with_invalid_id_fails(client, monkeypatch):
    """A malformed student id is a server error and must not modify any record"""
    monkeypatch.setitem(app.config, "PROPAGATE_EXCEPTIONS", False)
    response = client.post('/update/not-a-valid-id',
                           data={"name": "X", "email": "x@x.com", "course": "X"})
    assert response.status_code == 500
    with app.app_context():
        assert mongo.db.students.find_one({"_id": ObjectId(SEED_ID)})["name"] == "Test Student"


def test_delete_rejects_wrong_http_method(client):
    """Delete only accepts GET; a POST is 405 and the record survives"""
    response = client.post(f'/delete/{SEED_ID}')
    assert response.status_code == 405
    with app.app_context():
        assert mongo.db.students.count_documents({"_id": ObjectId(SEED_ID)}) == 1
