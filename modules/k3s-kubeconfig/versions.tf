terraform {
  # 1.12 is the oldest release line that still gets fixes (1.8 to 1.11 are end of life).
  # No providers: the fetch runs from the built-in terraform_data resource.
  required_version = ">= 1.12.0"
}
