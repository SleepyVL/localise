import Foundation

@MainActor
extension AppState
{
    var enabledSkills: [Skill]
    {
        skills.filter { settings.enabledSkills.contains($0.folderName) }
    }

    func refreshSkills()
    {
        skills = skillStore.list()
        //Forget switches for skills that no longer exist
        let names = Set(skills.map { $0.folderName })
        let kept = settings.enabledSkills.filter { names.contains($0) }
        if kept != settings.enabledSkills { settings.enabledSkills = kept }
    }

    func setSkill(_ folderName: String, enabled: Bool)
    {
        settings.enabledSkills.removeAll { $0 == folderName }
        if enabled { settings.enabledSkills.append(folderName) }
    }

    func createSkill(name: String, description: String, body: String) -> String?
    {
        do
        {
            let skill = try skillStore.create(name: name, description: description, body: body)
            refreshSkills()
            setSkill(skill.folderName, enabled: true)
            return nil
        }
        catch
        {
            return error.localizedDescription
        }
    }

    //Imported skills start off, as each one adds to every chat
    func importSkills(from folder: URL) -> String
    {
        do
        {
            let outcome = try skillStore.importSkills(from: folder)
            refreshSkills()
            return outcome.message
        }
        catch
        {
            return "The import failed: \(error.localizedDescription)"
        }
    }

    var skillTokenCost: Int
    {
        SkillPrompt.tokenEstimate(enabledSkills)
    }

    func updateSkill(_ skill: Skill, name: String, description: String, body: String) -> String?
    {
        do
        {
            try skillStore.update(skill, name: name, description: description, body: body)
            refreshSkills()
            return nil
        }
        catch
        {
            return error.localizedDescription
        }
    }

    func deleteSkill(_ skill: Skill)
    {
        try? skillStore.delete(skill)
        refreshSkills()
    }
}
