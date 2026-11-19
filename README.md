# Qatu Marketplace — DevOps Tracking

Release engineering and infrastructure tracking for the api and client repos.

## Activity 1 

Docker must already be running. Postgres is published on host port **55432**. SonarQube is at <http://localhost:9000> (`admin` / `admin` on the first login).

```bash
python3 -m pip install --user 'ansible>=9,<11'
export PATH="$HOME/.local/bin:$PATH"
ansible-galaxy collection install -r requirements.yml

sudo sysctl -w vm.max_map_count=262144

ansible-playbook playbooks/postgres-sonarqube.yml
docker exec -it sonar-postgres psql -U sonar -d sonar -c '\l'
```

Run the playbook a second time to confirm it does not recreate the database.
