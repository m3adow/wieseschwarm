mariadb -h mariadb-cluster-maxscale.mariadb.svc.cluster.local. \
      -u demo \
      -p"${DB_PASSWORD}" \
      --skip-ssl \
      demo <<'SQL'
CREATE TABLE IF NOT EXISTS visits (
  id INT AUTO_INCREMENT PRIMARY KEY,
  message VARCHAR(255),
  created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);
INSERT INTO visits (message) VALUES ('demo app initialized');
SQL
