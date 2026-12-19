use super::*;

fn space(id: &str, name: &str, folder: &Path, terminal: &str) -> Value {
    json!({"id":id,"name":name,"folder":folder,"machine":null,"active":false,
           "tabs":[{"terminals":[{"terminal":terminal}]}]})
}

#[test]
fn sessions_override_inherited_folders_and_never_follow_active_or_remote_spaces() {
    let project = std::env::current_dir().unwrap().canonicalize().unwrap();
    let other = std::env::temp_dir().canonicalize().unwrap();
    let mut wrong = space("active", "Other", &project, "t1");
    wrong["active"] = json!(true);
    let target = space("right", "Custom name", &other, "t2");
    let mut remote = space("remote", "Custom name", &project, "t2");
    remote["machine"] = json!("server");
    let list = json!({"spaces":[wrong,remote,target]});
    let mut projects = Projects::default();
    projects.owners.insert("t1".into(), other);
    projects.owners.insert("t2".into(), root(&project).to_owned());
    let result = projects.choices(&list, &project).unwrap();
    assert_eq!(result.len(), 1);
    assert_eq!(result[0].id.as_deref(), Some("right"));
    assert_eq!(result[0].project, project.to_str().unwrap());
}

#[test]
fn same_name_without_path_evidence_always_leaves_a_choice() {
    let projects = Projects::default();
    let project = Path::new("/different/work/project");
    let list = json!({"spaces":[space("s1", "project", Path::new("/elsewhere/project"), "t1")]});
    let result = projects.choices(&list, project).unwrap();
    assert_eq!(result.len(), 2);
    assert_eq!(result[0].id.as_deref(), Some("s1"));
    assert_eq!(result[1].id, None);
    assert_eq!(result[1].folder, "/different/work/project");
    assert_eq!(result[1].name, "project");
}

#[test]
fn two_spaces_are_not_collapsed_and_duplicate_ids_are_invalid() {
    let project = std::env::current_dir().unwrap().canonicalize().unwrap();
    let a = space("one", "Alias", &project, "t1");
    let b = space("two", "Alias", &project, "t2");
    let p = Projects::default();
    let result = p.choices(&json!({"spaces":[a,b]}), &project).unwrap();
    assert_eq!(result.len(), 2);
    assert_ne!(result[0].id, result[1].id);
    assert!(p.choices(&json!({"spaces":[a,a]}), &project).is_none());
    assert!(p.choices(&json!({}), &project).is_none());
    assert!(directory("relative").is_none());
}

#[test]
fn missing_space_creates_exactly_one_and_rejects_stale_create_after_refresh() {
    let project = std::env::current_dir().unwrap().canonicalize().unwrap();
    let p = Projects::default();
    let first = p.choices(&json!({"spaces":[]}), &project).unwrap();
    assert_eq!(first.len(), 1);
    assert_eq!(first[0].id, None);
    let fresh = p
        .choices(&json!({"spaces":[space("s1","Existing",&project,"t1")]}), &project)
        .unwrap();
    assert!(!fresh.contains(&first[0]));
    assert_eq!(fresh[0].id.as_deref(), Some("s1"));
}
