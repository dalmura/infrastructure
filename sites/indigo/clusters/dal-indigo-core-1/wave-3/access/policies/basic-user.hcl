path "public/+" {
  capabilities = ["read", "list"]

}

path "public/users/{{identity.entity.name}}/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}
