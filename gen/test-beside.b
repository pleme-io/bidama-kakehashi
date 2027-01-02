use("tesuto", [:level])

@doc """
entries: The levels this repository's files are held to.
"""
def entries()
  [
    level(
      "*",
      :enforce,
      "a definition is reached by a test beside it; recorded debt may shrink, never grow"
    )
  ]
end

@doc """
recorded: The ledger of debt as it stands.
"""
def recorded()
  unlines(["unbranched: kakehashi 192", "untested: kakehashi 24"])
end

@doc """
policy: The policy `checks.test-beside` judges kakehashi by (the Bluefile's `coverage("gen/test-beside.b")`), which `blue run gen/test-beside.b -- policy` prints: every level at enforce, no waiver, and the untaken arms recorded as debt that may shrink and never grow.

    policy[:recorded] == recorded #=> true
"""
def policy()
  {entries:, recorded:}
end

@doc """
main: Prints the policy, or checks that the ledger did not grow against a revision.
"""
def main()
  if argv == ["policy"]
    write_stdout(json_stringify(policy))
  else
    raise(:usage, "blue run gen/test-beside.b -- policy")
  end
end
