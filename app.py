from flask import Flask, render_template, request, redirect, url_for, jsonify
from flask_pymongo import PyMongo
from bson.objectid import ObjectId
from dotenv import load_dotenv
import certifi
import os

# Load env vars
load_dotenv()

app = Flask(__name__)
app.config["MONGO_URI"] = os.getenv("MONGO_URI")
app.secret_key = os.getenv("SECRET_KEY")

# Use certifi CA bundle explicitly for cross-platform TLS reliability
# (notably fixes common macOS certificate verification failures).
# Only for TLS connections (MongoDB Atlas "mongodb+srv://" or "tls=true"):
# passing tlsCAFile forces TLS, which breaks a plain MongoDB such as the CI
# test database or the MongoDB container on EC2.
_mongo_uri = (app.config["MONGO_URI"] or "").lower()
_mongo_uses_tls = _mongo_uri.startswith("mongodb+srv://") or "tls=true" in _mongo_uri or "ssl=true" in _mongo_uri
mongo = PyMongo(app, tlsCAFile=certifi.where()) if _mongo_uses_tls else PyMongo(app)

# Home page -> list students
@app.route('/')
def index():
    students = mongo.db.students.find()
    return render_template('index.html', students=students)

# Add student
@app.route('/add', methods=['GET', 'POST'])
def add_student():
    if request.method == 'POST':
        name = request.form['name']
        email = request.form['email']
        course = request.form['course']
        mongo.db.students.insert_one({
            "name": name,
            "email": email,
            "course": course
        })
        return redirect(url_for('index'))
    return render_template('add_student.html')

# Update student
@app.route('/update/<student_id>', methods=['GET', 'POST'])
def update_student(student_id):
    student = mongo.db.students.find_one({"_id": ObjectId(student_id)})
    if request.method == 'POST':
        new_name = request.form['name']
        new_email = request.form['email']
        new_course = request.form['course']
        mongo.db.students.update_one(
            {"_id": ObjectId(student_id)},
            {"$set": {"name": new_name, "email": new_email, "course": new_course}}
        )
        return redirect(url_for('index'))
    return render_template('update_student.html', student=student)


# Delete student
@app.route('/delete/<student_id>')
def delete_student(student_id):
    mongo.db.students.delete_one({"_id": ObjectId(student_id)})
    return redirect(url_for('index'))


# Health check -> deploy-verification gate used by the CI/CD pipeline.
# Returns 200 only when the app is up AND MongoDB answers a ping, plus the
# image version (git commit SHA baked in at build time) so the pipeline can
# prove the *new* container is the one serving traffic.
@app.route('/health')
def health():
    version = os.getenv("APP_VERSION", "unknown")
    try:
        mongo.cx.admin.command("ping")
    except Exception as exc:  # any DB/driver error means "not healthy"
        return jsonify(status="error", mongo="down", version=version,
                       error=type(exc).__name__), 503
    return jsonify(status="ok", mongo="up", version=version), 200


if __name__ == '__main__':
    app.run(host="0.0.0.0", debug=True, port=5000)


