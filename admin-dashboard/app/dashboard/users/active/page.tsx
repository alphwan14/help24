import { redirect } from "next/navigation";

// "Active" is a view of the one Users list now (UsersView: Active this week),
// with search and the same rows. Old links and bookmarks land there.
export default function ActiveUsersPage() {
  redirect("/dashboard/users?view=active");
}
