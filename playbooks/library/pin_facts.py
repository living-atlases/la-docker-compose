#!/usr/bin/python
"""Set host facts to the given values, for renders that must not depend on the controller.

`-e ansible_distribution=Ubuntu` only sets the top-level variable. Roles that read
`ansible_facts['distribution']` (ala-install since its ansible-core 2.24 refactor) do not
see it, and neither does `set_fact`. Facts a module returns do land in `ansible_facts`,
so this module returns its `facts` argument as facts.
"""
from ansible.module_utils.basic import AnsibleModule


def main():
    module = AnsibleModule(argument_spec={"facts": {"type": "dict", "required": True}},
                           supports_check_mode=True)
    module.exit_json(changed=False, ansible_facts=module.params["facts"])


if __name__ == "__main__":
    main()
