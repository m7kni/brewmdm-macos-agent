import BrewMDMProtocol
import BrewMDMXPC

package func brewMDMDaemonInstalledVersionProjection(
  _ content: HomebrewInventoryContentV1
) -> [BrewMDMDaemonInstalledVersion]? {
  let count = content.formulae.reduce(0) { $0 + $1.installed.count } + content.casks.count
  guard count <= Int(CompanionAppRuntimeLimitsV1.installedVersionEntryCount) else {
    return nil
  }

  var projection: [BrewMDMDaemonInstalledVersion] = []
  projection.reserveCapacity(count)
  for formula in content.formulae {
    let identity = "\(formula.identity.tap ?? "homebrew/core")/\(formula.identity.token)"
    for installed in formula.installed {
      guard let version = try? BrewMDMDaemonInstalledVersion(
        kind: .formula,
        identity: identity,
        version: installed.version
      ) else {
        return nil
      }
      projection.append(version)
    }
  }
  for cask in content.casks {
    guard let version = try? BrewMDMDaemonInstalledVersion(
      kind: .cask,
      identity: "\(cask.identity.tap ?? "homebrew/cask")/\(cask.identity.token)",
      version: cask.installedVersion
    ) else {
      return nil
    }
    projection.append(version)
  }
  return projection
}
