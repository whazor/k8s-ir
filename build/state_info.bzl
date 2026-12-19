"""Metadata shared by filesystem and process checkpoint actions."""

ImageInfo = provider(fields = ["ref", "catalog", "inputs", "uid"])
StateInfo = provider(fields = ["local_only", "memory", "images", "volumes", "mounts", "image"])

def merge_volumes(parent, seeds):
    volumes = dict(parent.volumes) if parent else {}
    for name, target in seeds.items():
        if StateInfo in target:
            groups = target[StateInfo].volumes
            if len(groups) == 1:
                volumes[name] = groups.values()[0]
            elif name in groups:
                volumes[name] = groups[name]
            else:
                fail("Select a named volume from %s: %s" % (target.label, groups.keys()))
        else:
            volumes[name] = target.files
    return volumes
